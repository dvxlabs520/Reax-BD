/// Databases in a browser, on IndexedDB.
library;

import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../core/errors/exceptions.dart';
import '../core/logging/log_output.dart';
import '../core/storage/memory_engine.dart';
import '../core/storage/memtable.dart';
import '../core/storage/storage_engine.dart';
import '../core/storage/sync_mode.dart';
import '../core/util/byte_key.dart';
import 'database_host.dart';
import 'indexed_db.dart';

/// The host of this platform.
final DatabaseHost databaseHost = _WebHost();

/// Bounds nothing: the table of a [MemoryEngine] is never flushed.
const int _unbounded = 9007199254740991;

final class _WebHost implements DatabaseHost {
  /// Restores under way, in memory until they are complete.
  final Map<String, _StagingSite> _stagings = <String, _StagingSite>{};
  int _nextStaging = 0;

  @override
  bool get usesFiles => false;

  @override
  bool get hasIsolates => false;

  /// Not `p.canonicalize`, which resolves a path against the address of the
  /// page: the same database would change with the page that opens it.
  @override
  String canonicalize(String path) => p.posix.normalize(path);

  @override
  Future<void> prepare(String path, String canonical) async {}

  @override
  Future<DatabaseSite> acquire(String canonical) async =>
      _stagings[canonical] ?? await _acquire(canonical);

  Future<_IndexedSite> _acquire(String canonical) async {
    PageLock? lock = await PageLock.acquire(canonical);
    // A page being reloaded holds its lock until the browser discards it.
    for (int i = 0; i < 10 && lock == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      lock = await PageLock.acquire(canonical);
    }
    if (lock == null) {
      throw DatabaseLockedException(
        'Database "$canonical" is already open in another tab or window of '
        'this site. Only one may use a database at a time.',
        path: canonical,
      );
    }
    try {
      return _IndexedSite(
        lock,
        (await IndexedDatabase.open(canonical, create: true))!,
      );
    } catch (_) {
      await lock.release();
      rethrow;
    }
  }

  /// The browser APIs report their errors as [StorageException] already.
  @override
  StorageException? storageError(Object error, String? path) => null;

  @override
  Archive archiveAt(String path) => throw const UnsupportedApiException(
    'A browser has no files to export to or import from. Use exportToBytes() '
    'and ReaxDB.importFromBytes().',
  );

  @override
  Archive temporaryArchive(String path) => MemoryArchive();

  @override
  Future<String> resolveRestoreTarget(String path) async => path;

  @override
  Future<void> checkRestoreTarget(
    String path, {
    required bool overwrite,
  }) async {
    if (!overwrite && await databaseExists(path)) {
      throw DatabaseLockedException(
        'There is a database at "$path" already. Pass overwrite: true to '
        'replace it.',
        path: path,
      );
    }
  }

  @override
  String createStaging(String path) {
    final String staging = canonicalize('$path.importing-${_nextStaging++}');
    _stagings[staging] = _StagingSite();
    return staging;
  }

  @override
  Future<void> installStaging(
    String staging,
    String path, {
    required bool overwrite,
  }) async {
    await checkRestoreTarget(path, overwrite: overwrite);
    // Fails when a page has the database open. One transaction replaces
    // everything, so there is never a mix, or nothing, to be found there.
    final _IndexedSite target = await _acquire(canonicalize(path));
    try {
      final _StagingSite source = _stagings[staging]!;
      await target.database.replaceAll(
        source.header!,
        source.table.entries.map(
          (MapEntry<ByteKey, MemTableValue> entry) =>
              (entry.key.bytes, entry.value.value),
        ),
      );
    } finally {
      await target.release();
    }
    _stagings.remove(staging);
  }

  @override
  Future<void> discardStaging(String staging) async =>
      _stagings.remove(staging);

  @override
  Future<bool> databaseExists(String path) async {
    final IndexedDatabase? database = await IndexedDatabase.open(
      canonicalize(path),
      create: false,
    );
    if (database == null) return false;
    try {
      return await database.readHeader() != null;
    } finally {
      database.close();
    }
  }

  @override
  Future<bool> deleteDatabase(String path) async {
    if (!await databaseExists(path)) return false;
    final String canonical = canonicalize(path);
    final _IndexedSite site = await _acquire(canonical);
    try {
      site.database.close();
      await IndexedDatabase.delete(canonical);
    } finally {
      await site.release();
    }
    return true;
  }

  @override
  Future<void Function()> releaseLogFiles(
    String path,
    List<LogOutput> outputs,
  ) async => () {};
}

/// A database whose lock is held.
final class _IndexedSite implements DatabaseSite {
  _IndexedSite(this._lock, this.database);

  final PageLock _lock;
  final IndexedDatabase database;

  @override
  String get headerPath => database.path;

  @override
  Future<Uint8List?> readHeader() => database.readHeader();

  @override
  Future<void> writeHeader(Uint8List document) =>
      database.writeHeader(document);

  @override
  Future<DatabaseEngine> openEngine({
    required SyncMode syncMode,
    required int memtableSizeBytes,
    required void Function(Object error, StackTrace stack) onMaintenanceError,
  }) async {
    final MemTable table = MemTable(maxSizeBytes: _unbounded);
    await database.load(table.put);
    return MemoryEngine(
      table,
      _IndexedLog(database, durable: syncMode == SyncMode.full),
    );
  }

  @override
  Future<void> release() async {
    database.close();
    await _lock.release();
  }
}

/// The durable side of a [MemoryEngine] on IndexedDB.
final class _IndexedLog implements EntryLog {
  _IndexedLog(this._database, {required this._durable});

  final IndexedDatabase _database;
  final bool _durable;

  @override
  Future<void> commit(List<WriteOp> ops) => _database.commit(
    ops.map((WriteOp op) => (op.key, op.value)),
    durable: _durable,
  );

  @override
  Future<void> sync() => _durable ? Future<void>.value() : _database.sync();

  /// The connection stays open for the header; the site closes it.
  @override
  Future<void> close() async {}
}

/// A database being restored: only in memory until it is installed.
final class _StagingSite implements DatabaseSite {
  final MemTable table = MemTable(maxSizeBytes: _unbounded);
  Uint8List? header;

  @override
  String get headerPath => 'memory';

  @override
  Future<Uint8List?> readHeader() async => header;

  @override
  Future<void> writeHeader(Uint8List document) async => header = document;

  @override
  Future<DatabaseEngine> openEngine({
    required SyncMode syncMode,
    required int memtableSizeBytes,
    required void Function(Object error, StackTrace stack) onMaintenanceError,
  }) async => MemoryEngine(table);

  @override
  Future<void> release() async {}
}
