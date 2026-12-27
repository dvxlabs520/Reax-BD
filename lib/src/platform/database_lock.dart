/// The exclusive lock on a database directory.
library;

import 'dart:ffi' show Finalizable, Pointer, Void;
import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/errors/exceptions.dart';
import '../core/platform/native_io.dart';
import 'database_host.dart';

/// The exclusive lock on a database directory.
///
/// Two locks are taken, on two files:
///
/// - On Linux, Android, macOS and iOS, a `flock(2)` on `<path>/LOCK.flock`,
///   taken through [NativeIo]. A `flock` belongs to one open file
///   description, so it excludes another isolate of this process and a
///   second open of the same directory through a different spelling of its
///   path (a symlink, or different letter case on a case-insensitive file
///   system). A native finalizer closes it if the isolate that holds it goes
///   away without closing the database.
/// - Everywhere, the `dart:io` advisory lock on `<path>/LOCK`, as in 2.0. It
///   excludes other processes, including ones running ReaxDB 2.0.0. (On
///   Windows it is a `LockFileEx` lock, which also excludes other isolates.)
///
/// They use separate files because POSIX releases ALL of a process's
/// `fcntl` locks on a file when ANY descriptor of that file is closed, and
/// because `flock` and `fcntl` locks on one file interact on some systems.
/// Only the holder of the `flock` ever opens `LOCK`. The operating system
/// drops both when the process dies, so a crash never leaves a stale lock.
final class DatabaseLock implements Finalizable {
  DatabaseLock._(this._fd, this._handle);

  /// Name of the `flock` file next to [databaseLockFileName].
  static const String isolateLockFileName = 'LOCK.flock';

  final int? _fd;
  final RandomAccessFile _handle;
  bool _released = false;

  /// Takes the lock of the database directory [canonical].
  static Future<DatabaseLock> acquire(String canonical) async {
    int? fd;
    final NativeIo? io = NativeIo.instance;
    if (io != null) {
      final File isolateLock = File(p.join(canonical, isolateLockFileName));
      if (!await isolateLock.exists()) await isolateLock.create();
      final int result = io.tryLockExclusive(isolateLock.path);
      if (result == NativeIo.lockBusy) {
        throw DatabaseLockedException(
          'Database at "$canonical" is already open: by another isolate of '
          'this process, or by another ReaxDB instance that opened the same '
          'directory through a different path. Close that instance first; '
          'only one may write a database at a time.',
          path: canonical,
        );
      }
      if (result == NativeIo.lockUnopenable) {
        // Going on without it could let two isolates write one database.
        throw StorageException(
          'Cannot open the lock file of the database. Check that this '
          'process may write to it',
          path: isolateLock.path,
        );
      }
      // lockUnsupported: this file system has no flock; the process-level
      // lock below still applies.
      if (result >= 0) fd = result;
    }

    final File file = File(p.join(canonical, databaseLockFileName));
    final RandomAccessFile handle;
    try {
      handle = await file.open(mode: FileMode.append);
      try {
        await handle.lock(FileLock.exclusive);
      } on FileSystemException catch (error) {
        await handle.close();
        throw DatabaseLockedException(
          'Database at "$canonical" is locked by another process',
          path: canonical,
          cause: error,
        );
      }
    } catch (_) {
      if (fd != null) io!.unlock(fd);
      rethrow;
    }
    try {
      await handle.truncate(0);
      await handle.setPosition(0);
      await handle.writeString('$pid\n${DateTime.now().toIso8601String()}\n');
    } catch (_) {
      // The lock itself is what matters; the contents are informational.
    }
    final DatabaseLock lock = DatabaseLock._(fd, handle);
    if (fd != null) {
      io!.closeFinalizer.attach(
        lock,
        Pointer<Void>.fromAddress(fd),
        detach: lock,
      );
    }
    return lock;
  }

  /// Releases the lock. Safe to call more than once.
  Future<void> release() async {
    if (_released) return;
    _released = true;
    try {
      await _handle.unlock();
    } catch (_) {
      // Already released, for example because the file was removed.
    }
    try {
      await _handle.close();
    } catch (_) {
      // Nothing further to do while closing.
    }
    final int? fd = _fd;
    if (fd != null) {
      final NativeIo io = NativeIo.instance!;
      io.closeFinalizer.detach(this);
      io.unlock(fd);
    }
  }
}
