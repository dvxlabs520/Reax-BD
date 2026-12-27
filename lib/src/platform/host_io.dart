/// Databases in directories, on `dart:io`.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/errors/exceptions.dart';
import '../core/logging/file_log_output.dart';
import '../core/logging/log_output.dart';
import '../core/platform/native_io.dart';
import '../core/storage/lsm_storage_engine.dart';
import '../core/storage/sync_mode.dart';
import '../legacy/legacy_migrator.dart';
import 'database_host.dart';
import 'database_lock.dart';
import 'restore_files.dart';

/// The host of this platform.
const DatabaseHost databaseHost = _IoHost();

final class _IoHost implements DatabaseHost {
  const _IoHost();

  @override
  bool get usesFiles => true;

  @override
  bool get hasIsolates => true;

  @override
  String canonicalize(String path) => p.canonicalize(path);

  @override
  Future<bool> databaseExists(String path) => databaseExistsAt(path);

  @override
  Future<bool> deleteDatabase(String path) => deleteDatabaseDirectory(path);

  @override
  Future<void> prepare(String path, String canonical) async {
    // Finish (or discard) a 1.x migration a crash interrupted, before the
    // directory is created: an interrupted swap can leave the path missing.
    await LegacyMigration.recoverInterrupted(canonical);
    await recoverInterruptedRestore(canonical);
    final Directory directory = Directory(path);
    await directory.create(recursive: true);
    restrictToOwner(directory.path, directory: true);
  }

  @override
  Future<DatabaseSite> acquire(String canonical) async =>
      _DirectorySite(canonical, await DatabaseLock.acquire(canonical));

  @override
  StorageException? storageError(Object error, String? path) {
    if (error is! FileSystemException) return null;
    final String target = error.path ?? path ?? '';
    final bool relativeOnMobile =
        path != null &&
        !p.isAbsolute(path) &&
        (Platform.isIOS || Platform.isAndroid);
    return StorageException(
      '${error.message}${target.isEmpty ? '' : ' ("$target")'}'
      '${error.osError == null ? '' : ': ${error.osError!.message}'}'
      '${relativeOnMobile ? '. "$path" is a relative path, which iOS and '
                'Android resolve against a read-only directory: pass an '
                'absolute path, for example a subdirectory of '
                'getApplicationSupportDirectory() from path_provider' : ''}',
      path: target.isEmpty ? null : target,
      cause: error,
    );
  }

  @override
  Archive archiveAt(String path) => _FileArchive(path);

  @override
  Archive temporaryArchive(String path) =>
      _FileArchive('$path.rekey-${DateTime.now().microsecondsSinceEpoch}.rxdb');

  @override
  Future<String> resolveRestoreTarget(String path) => followLink(path);

  @override
  Future<void> checkRestoreTarget(
    String path, {
    required bool overwrite,
  }) async {
    await checkRestoreDirectory(path, overwrite);
    // The directory is free, but the database may be next to it. Restoring
    // now would make the next open discard it.
    if (!overwrite && await databaseExistsAt(path)) {
      throw DatabaseLockedException(
        'There is a database for "$path" already: a crash interrupted a '
        'restore or a migration of it, and opening it completes that. Pass '
        'overwrite: true to replace it.',
        path: path,
      );
    }
  }

  @override
  String createStaging(String path) =>
      '${p.absolute(path)}.importing-${DateTime.now().microsecondsSinceEpoch}';

  @override
  Future<void> installStaging(
    String staging,
    String path, {
    required bool overwrite,
  }) async {
    // Durable before the swap: it is what lets a crash midway be finished.
    final File marker = File(p.join(staging, restoreCompleteMarker));
    final RandomAccessFile markerFile = await marker.open(mode: FileMode.write);
    try {
      await markerFile.flush();
    } finally {
      await markerFile.close();
    }
    syncDirectory(staging);
    // The database being replaced may be one that a crash left next to where
    // it belongs. Left there, it would claim that place.
    if (overwrite && await LegacyMigration.isInterruptedAfterCompletion(path)) {
      await LegacyMigration.discardCompleted(path);
    }
    await installRestoredDatabase(Directory(staging), path, overwrite);
  }

  @override
  Future<void> discardStaging(String staging) async {
    final Directory directory = Directory(staging);
    if (await directory.exists()) {
      await retryWhileBusy(() => directory.delete(recursive: true));
    }
  }

  @override
  Future<void Function()> releaseLogFiles(
    String path,
    List<LogOutput> outputs,
  ) async {
    final List<void Function()> reopen = <void Function()>[
      for (final LogOutput output in outputs)
        if (output is FileLogOutput &&
            p.isWithin(path, canonicalize(output.filePath)))
          await releaseLogFile(output),
    ];
    return () {
      for (final void Function() each in reopen) {
        each();
      }
    };
  }
}

/// A database directory whose lock is held.
final class _DirectorySite implements DatabaseSite {
  _DirectorySite(this._directory, this._lock);

  final String _directory;
  final DatabaseLock _lock;

  @override
  String get headerPath => p.join(_directory, databaseHeaderFileName);

  @override
  Future<Uint8List?> readHeader() async {
    final File file = File(headerPath);
    return await file.exists() ? await file.readAsBytes() : null;
  }

  @override
  Future<void> writeHeader(Uint8List document) async {
    final File temporary = File('$headerPath.tmp');
    await temporary.writeAsBytes(document, flush: true);
    await temporary.rename(headerPath);
    syncDirectory(_directory);
  }

  @override
  Future<DatabaseEngine> openEngine({
    required SyncMode syncMode,
    required int memtableSizeBytes,
    required void Function(Object error, StackTrace stack) onMaintenanceError,
  }) => LsmStorageEngine.open(
    directory: _directory,
    syncMode: syncMode,
    memtableSizeBytes: memtableSizeBytes,
    onMaintenanceError: onMaintenanceError,
  );

  @override
  Future<void> release() => _lock.release();
}

/// An archive in a file.
final class _FileArchive implements Archive {
  const _FileArchive(this.path);

  @override
  final String path;

  /// Written to a temporary file and renamed, so a crash never destroys an
  /// earlier archive at the same path.
  @override
  Future<void> write(Future<void> Function(Sink<List<int>> out) body) async {
    final File target = File(path);
    await target.parent.create(recursive: true);
    final File temporary = File(
      '$path.tmp-${DateTime.now().microsecondsSinceEpoch}',
    );
    // Owner-only before any data is written: an archive may be plaintext.
    await temporary.create();
    restrictToOwner(temporary.path, directory: false);
    final IOSink sink = temporary.openWrite();
    try {
      await body(sink);
      await sink.flush();
      await sink.close();
      await temporary.rename(target.path);
      syncDirectory(target.parent.path);
    } catch (_) {
      await sink.close().catchError((Object _) {});
      if (await temporary.exists()) await temporary.delete();
      rethrow;
    }
  }

  @override
  Future<ArchiveSource> open() async {
    final File file = File(path);
    if (!await file.exists()) {
      throw CorruptionException('Archive not found: $path', path: path);
    }
    final int length = await file.length();
    return _FileSource(await file.open(), length);
  }

  @override
  Future<void> delete() async {
    final File file = File(path);
    if (await file.exists()) await file.delete();
  }
}

final class _FileSource implements ArchiveSource {
  _FileSource(this._file, this.length);

  final RandomAccessFile _file;

  @override
  final int length;

  @override
  Future<Uint8List> read(int count) => _file.read(count);

  @override
  Future<void> setPosition(int offset) => _file.setPosition(offset);

  @override
  Future<void> close() => _file.close();
}
