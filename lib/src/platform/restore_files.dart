/// Swapping a restored database directory into place, safely against crashes.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

import '../core/errors/exceptions.dart';
import '../core/platform/native_io.dart';
import '../core/storage/lsm_storage_engine.dart';
import '../core/wal/write_ahead_log.dart' show WriteAheadLog;
import '../legacy/legacy_migrator.dart';
import 'database_host.dart';
import 'database_lock.dart';

/// Retries [action] while Windows reports a sharing violation.
///
/// Windows refuses to rename or delete a file that any process still has
/// open, and antivirus scanners and the search indexer open freshly written
/// files for a moment. Elsewhere [action] runs once.
Future<void> retryWhileBusy(Future<void> Function() action) async {
  for (int attempt = 1; ; attempt++) {
    try {
      await action();
      return;
    } on FileSystemException {
      if (!Platform.isWindows || attempt >= 20) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 25 * attempt));
    }
  }
}

/// Throws unless [path] may receive a restored database: it must be absent
/// or empty, or, with [overwrite], hold a ReaxDB database.
Future<void> checkRestoreDirectory(String path, bool overwrite) async {
  final Directory target = Directory(path);
  if (!await target.exists() || await target.list().isEmpty) return;
  if (!overwrite) {
    throw DatabaseLockedException(
      'Target directory "$path" is not empty. Pass overwrite: true to '
      'replace the ReaxDB database in it.',
      path: path,
    );
  }
  if (!await File(p.join(path, databaseHeaderFileName)).exists()) {
    throw DatabaseLockedException(
      'Target directory "$path" is not empty and is not a ReaxDB database. '
      'importFrom only replaces ReaxDB databases; choose an empty or new '
      'directory.',
      path: path,
    );
  }
}

/// File written into a staging directory once its restore is complete,
/// before it is moved into place. It tells [recoverInterruptedRestore]
/// that the staged database may finish replacing the original.
const String restoreCompleteMarker = 'RESTORE_COMPLETE';

/// Finishes or undoes a restore into [path] that a crash interrupted while
/// swapping directories, so the next open never sees an empty database.
///
/// It acts only when [path] holds no database (no header file), which
/// happens exactly when the swap stopped between moving the original away
/// and moving the restored copy in. A complete restore is then moved into
/// place; without one, the original goes back. Files something else created
/// in [path] meanwhile are kept.
///
/// When [path] holds a database, original copies left behind by a finished
/// swap are deleted, and so is what an interrupted restore or rekey left
/// next to it, once old enough that no process can still be using it.
///
/// When [path] is a link, all of this happens where it points, as in
/// `ReaxDB.importFrom`.
Future<void> recoverInterruptedRestore(String path) async {
  final String absolute = p.absolute(await followLink(path));
  final Directory parent = Directory(p.dirname(absolute));
  final _Leftovers leftovers = await _Leftovers.of(absolute);
  final List<Directory> staged = leftovers.staged;
  final List<File> rekeyArchives = leftovers.rekeyArchives;
  final List<Directory> replaced = leftovers.replaced;
  if (staged.isEmpty && replaced.isEmpty && rekeyArchives.isEmpty) return;

  final Directory target = Directory(absolute);
  final bool targetMissing = !await File(
    p.join(absolute, databaseHeaderFileName),
  ).exists();
  if (targetMissing) {
    final Directory? source = await leftovers.swapSource();
    if (source == null) return;
    if (await target.exists()) {
      // Nobody holds a lock on a directory without a database.
      await _moveEntries(target, source, owned: _isLockEntry);
      await retryWhileBusy(() => target.delete(recursive: true));
    }
    await retryWhileBusy(() => source.rename(absolute));
    syncDirectory(parent.path);
    staged.remove(source);
    replaced.remove(source);
  }
  final File marker = File(p.join(absolute, restoreCompleteMarker));
  if (await marker.exists()) await marker.delete();
  // The database is in place, so nothing below may keep it from opening:
  // what cannot be deleted now is tried again by the next open.
  Future<void> bestEffort(Future<void> Function() cleanup) async {
    try {
      await cleanup();
    } on FileSystemException {
      // See above.
    }
  }

  for (final Directory old in replaced) {
    await bestEffort(() => _discardReplaced(old, absolute));
  }
  // A rekey archive is encrypted with a key that died with its process. A
  // staged restore is complete or not, but the database in place is newer
  // knowledge than either; left behind, it would come back if the user
  // deleted the database later.
  for (final FileSystemEntity leftover in <FileSystemEntity>[
    ...rekeyArchives,
    ...staged,
  ]) {
    if (_isAbandoned(leftover.path)) {
      await bestEffort(
        () => retryWhileBusy(() => leftover.delete(recursive: true)),
      );
    }
  }
}

/// What restores and rekeys left next to a database directory, oldest first.
final class _Leftovers {
  _Leftovers._(this.staged, this.replaced, this.rekeyArchives);

  static Future<_Leftovers> of(String absolute) async {
    final List<Directory> staged = <Directory>[];
    final List<Directory> replaced = <Directory>[];
    final List<File> rekeyArchives = <File>[];
    final Directory parent = Directory(p.dirname(absolute));
    final String base = p.basename(absolute);
    // Windows paths compare without regard to case (and the canonical path
    // is lowercased there).
    bool startsWith(String name, String prefix) => Platform.isWindows
        ? name.toLowerCase().startsWith(prefix.toLowerCase())
        : name.startsWith(prefix);
    if (await parent.exists()) {
      await for (final FileSystemEntity entity in parent.list()) {
        final String name = p.basename(entity.path);
        if (_createdAt(name) == null) continue;
        if (entity is File && startsWith(name, '$base.rekey-')) {
          rekeyArchives.add(entity);
        }
        if (entity is! Directory) continue;
        if (startsWith(name, '$base.importing-')) staged.add(entity);
        if (startsWith(name, '$base.replaced-')) replaced.add(entity);
      }
    }
    // The names end in a timestamp: the newest sorts last.
    int byName(Directory a, Directory b) => a.path.compareTo(b.path);
    staged.sort(byName);
    replaced.sort(byName);
    return _Leftovers._(staged, replaced, rekeyArchives);
  }

  /// Copies made by restores, complete or not.
  final List<Directory> staged;

  /// Originals that a restore moved away.
  final List<Directory> replaced;

  final List<File> rekeyArchives;

  /// The copy that takes the place of a database that is missing: the newest
  /// complete restore, or else the original.
  Future<Directory?> swapSource() async {
    for (final Directory dir in staged.reversed) {
      if (await _isComplete(dir)) return dir;
    }
    return replaced.isEmpty ? null : replaced.last;
  }

  static Future<bool> _isComplete(Directory staged) =>
      File(p.join(staged.path, restoreCompleteMarker)).exists();
}

/// Whether opening [path] would find a database: one that is there, or one
/// that a crash left next to it in the middle of a restore or of a 1.x
/// migration. Changes nothing.
Future<bool> databaseExistsAt(String path) async {
  final String absolute = p.absolute(await followLink(p.canonicalize(path)));
  Future<bool> hasHeader(String directory) =>
      File(p.join(directory, databaseHeaderFileName)).exists();
  if (await hasHeader(absolute)) return true;
  if (await LegacyMigration.isInterruptedAfterCompletion(absolute)) return true;
  final Directory? source = await (await _Leftovers.of(absolute)).swapSource();
  return source != null && await hasHeader(source.path);
}

/// Where [path] points when it is a link, even to something that does not
/// exist (a restore through the link that a crash interrupted), else [path].
Future<String> followLink(String path) async {
  // The bound is the usual one of operating systems, for a link to itself.
  for (int i = 0; i < 40 && await FileSystemEntity.isLink(path); i++) {
    final String parent = await Directory(
      p.dirname(p.absolute(path)),
    ).resolveSymbolicLinks();
    path = p.normalize(p.join(parent, await Link(path).target()));
  }
  return path;
}

/// How old a temporary file of a restore or rekey must be before it counts
/// as abandoned rather than in use by another process.
const Duration _abandonedAfter = Duration(days: 1);

/// When the temporary file or directory called [name] was created, in
/// microseconds: its name ends in it (`...-<micros>` or `...-<micros>.rxdb`).
///
/// Null for a number that is not a time, so a database or directory of the
/// user that happens to be called `<database>.replaced-2` is never taken for
/// one, nor one that ends in a date. Any other time will do, as the clock of
/// a device can be decades behind.
int? _createdAt(String name) {
  final int? micros = int.tryParse(
    name.substring(name.lastIndexOf('-') + 1).replaceFirst('.rxdb', ''),
  );
  return micros != null && micros >= 100000000 ? micros : null;
}

/// Whether [path], one of those, is abandoned. One from a clock that was
/// wrong has no age.
bool _isAbandoned(String path) {
  final int created = _createdAt(p.basename(path)) ?? 0;
  return created > DateTime.utc(2024).microsecondsSinceEpoch &&
      DateTime.now().microsecondsSinceEpoch - created >
          _abandonedAfter.inMicroseconds;
}

/// Whether [name] is a file or directory ReaxDB itself keeps in a database
/// directory.
bool _isDatabaseEntry(String name) =>
    _isLockEntry(name) ||
    name == databaseHeaderFileName ||
    name == restoreCompleteMarker ||
    name.startsWith('$databaseHeaderFileName.') ||
    LsmStorageEngine.ownsEntry(name);

bool _isLockEntry(String name) =>
    name == databaseLockFileName || name == DatabaseLock.isolateLockFileName;

/// Moves every entry of [from] that is not [owned] to [to], under another
/// name when [to] already has an entry called the same.
Future<void> _moveEntries(
  Directory from,
  Directory to, {
  required bool Function(String name) owned,
}) async {
  if (!await from.exists()) return;
  await for (final FileSystemEntity entity in from.list(followLinks: false)) {
    final String name = p.basename(entity.path);
    if (owned(name)) continue;
    await to.create(recursive: true);
    String destination = p.join(to.path, name);
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      destination =
          '$destination.kept-${DateTime.now().microsecondsSinceEpoch}';
    }
    await retryWhileBusy(() => entity.rename(destination));
  }
}

/// Deletes [old], a database that a restore into [path] replaced, after
/// moving to [path] whatever in it is not ReaxDB's: files of the app, or
/// those of a 1.x database opened with [LegacyMigrationMode.off].
Future<void> _discardReplaced(Directory old, String path) async {
  await _moveEntries(old, Directory(path), owned: _isDatabaseEntry);
  await _moveEntries(
    Directory(p.join(old.path, 'wal')),
    Directory(p.join(path, 'wal')),
    owned: WriteAheadLog.ownsFile,
  );
  await retryWhileBusy(() => old.delete(recursive: true));
}

/// Moves a restored database from [staging] to [path], replacing what is
/// there only when [overwrite] allows it and the target is a ReaxDB
/// database (or empty), under that database's own lock.
Future<void> installRestoredDatabase(
  Directory staging,
  String path,
  bool overwrite,
) async {
  // Checked again: the target may have changed while the archive restored.
  await checkRestoreDirectory(path, overwrite);
  final Directory target = Directory(path);
  if (await target.exists() && await target.list().isEmpty) {
    await retryWhileBusy(target.delete);
  }
  if (!await target.exists()) {
    await retryWhileBusy(() => staging.rename(path));
    syncDirectory(p.dirname(p.absolute(path)));
    await File(p.join(path, restoreCompleteMarker)).delete();
    return;
  }
  // Taking the existing database's lock proves no instance has it open, so
  // it is never replaced underneath one. The lock is released before the
  // rename because Windows cannot rename a directory holding an open file.
  final DatabaseLock lock = await DatabaseLock.acquire(p.canonicalize(path));
  await lock.release();
  final String replaced =
      '$path.replaced-${DateTime.now().microsecondsSinceEpoch}';
  // A crash between these two renames leaves [path] missing; the next open
  // finishes the swap (see recoverInterruptedRestore).
  await retryWhileBusy(() => target.rename(replaced));
  await retryWhileBusy(() => staging.rename(path));
  syncDirectory(p.dirname(p.absolute(path)));
  await File(p.join(path, restoreCompleteMarker)).delete();
  await _discardReplaced(Directory(replaced), path);
}

/// Deletes the database in the directory [path] and the directory, or only
/// the database when the directory holds other files too.
///
/// Returns false when there is no database there.
Future<bool> deleteDatabaseDirectory(String path) async {
  // As the next open would: a restore or migration that a crash interrupted
  // could otherwise bring the database back. A migrated copy next to a
  // database that is in place is deleted below instead.
  final String target = p.absolute(await followLink(p.normalize(path)));
  final File header = File(p.join(target, databaseHeaderFileName));
  if (!await header.exists()) {
    await LegacyMigration.recoverInterrupted(p.canonicalize(path));
  }
  await recoverInterruptedRestore(p.canonicalize(path));
  if (!await header.exists()) return false;
  // Proves that nothing has it open; released before deleting because
  // Windows does not delete open files.
  final DatabaseLock lock = await DatabaseLock.acquire(p.canonicalize(target));
  await lock.release();
  // The same for the copies that recovery leaves alone while the database is
  // in place. They go first: a crash here leaves the database as it was.
  await LegacyMigration.discardCompleted(p.canonicalize(path));
  final _Leftovers leftovers = await _Leftovers.of(target);
  for (final Directory old in leftovers.replaced) {
    await _discardReplaced(old, target);
  }
  for (final Directory staged in leftovers.staged) {
    if (await _Leftovers._isComplete(staged)) {
      await retryWhileBusy(() => staged.delete(recursive: true));
    }
  }

  final Directory wal = Directory(p.join(target, 'wal'));
  final bool onlyOurs =
      await _allOwned(Directory(target), _isDatabaseEntry) &&
      await _allOwned(wal, WriteAheadLog.ownsFile);
  if (onlyOurs) {
    // Gone at once, whatever happens next: a crash leaves a directory that a
    // later open takes for an abandoned restore, and removes.
    final Directory doomed = Directory(
      '$target.importing-${DateTime.now().microsecondsSinceEpoch}',
    );
    await retryWhileBusy(() => Directory(target).rename(doomed.path));
    await retryWhileBusy(() => doomed.delete(recursive: true));
    return true;
  }
  // The header goes last: until then the database counts as existing, and
  // deleting it again finishes the work.
  for (final Directory directory in <Directory>[
    Directory(p.join(target, 'tables')),
    wal,
  ]) {
    await _deleteOwned(
      directory,
      p.equals(directory.path, wal.path) ? WriteAheadLog.ownsFile : (_) => true,
    );
  }
  await _deleteOwned(
    Directory(target),
    (String name) =>
        _isDatabaseEntry(name) &&
        name != databaseHeaderFileName &&
        !LsmStorageEngine.ownsEntry(name),
  );
  await retryWhileBusy(
    () => File(p.join(target, databaseHeaderFileName)).delete(),
  );
  return true;
}

Future<bool> _allOwned(
  Directory directory,
  bool Function(String name) owned,
) async {
  if (!await directory.exists()) return true;
  return directory
      .list(followLinks: false)
      .every((FileSystemEntity entity) => owned(p.basename(entity.path)));
}

/// Deletes the [owned] entries of [directory], and the directory if nothing
/// is left in it.
Future<void> _deleteOwned(
  Directory directory,
  bool Function(String name) owned,
) async {
  if (!await directory.exists()) return;
  bool empty = true;
  await for (final FileSystemEntity entity in directory.list(
    followLinks: false,
  )) {
    if (owned(p.basename(entity.path))) {
      await retryWhileBusy(() => entity.delete(recursive: true));
    } else {
      empty = false;
    }
  }
  if (empty) await retryWhileBusy(directory.delete);
}
