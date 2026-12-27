/// What a database needs from the platform it runs on.
///
/// The engine, the queries, the indexes and the transactions are plain Dart.
/// Everything that touches a file system or a browser API is behind
/// [DatabaseHost], which has two implementations: files (`host_io.dart`) and
/// IndexedDB (`host_web.dart`). `host.dart` picks one at compile time, so
/// neither is ever compiled for the other platform.
library;

import 'dart:async';
import 'dart:typed_data';

import '../core/errors/exceptions.dart';
import '../core/logging/log_output.dart';
import '../core/storage/storage_engine.dart';
import '../core/storage/sync_mode.dart';

/// Name of the lock file inside a database directory.
const String databaseLockFileName = 'LOCK';

/// Name of the header file inside a database directory.
const String databaseHeaderFileName = 'reaxdb.meta';

/// The storage engine of an open database, with what the facade needs
/// beyond [StorageEngine].
abstract interface class DatabaseEngine implements StorageEngine {
  /// Escalates the durability of everything written so far to [mode].
  Future<void> syncTo(SyncMode mode);

  /// Calls [visit] with every stored entry, oldest data first. A later call
  /// for a key supersedes an earlier one; a null value is a deletion.
  Future<void> forEachOldestFirst(
    void Function(Uint8List key, Uint8List? value) visit,
  );
}

/// One database, held exclusively until [release].
abstract interface class DatabaseSite {
  /// Where the header is kept, for error messages.
  String get headerPath;

  /// The stored header document, or null for a new database.
  Future<Uint8List?> readHeader();

  /// Replaces the header document atomically.
  Future<void> writeHeader(Uint8List document);

  /// Opens the storage engine. [onMaintenanceError] receives a background
  /// flush or compaction that fails after its write is already durable.
  Future<DatabaseEngine> openEngine({
    required SyncMode syncMode,
    required int memtableSizeBytes,
    required void Function(Object error, StackTrace stack) onMaintenanceError,
  });

  /// Lets others open the database. The engine must be closed first.
  Future<void> release();
}

/// The bytes of an archive, read in order.
abstract interface class ArchiveSource {
  /// Size of the archive in bytes.
  int get length;

  /// Reads up to [count] bytes; fewer only at the end of the archive.
  Future<Uint8List> read(int count);

  /// Moves the next [read] to [offset].
  Future<void> setPosition(int offset);

  /// Releases the archive.
  Future<void> close();
}

/// Somewhere a backup archive is written to and read from.
abstract interface class Archive {
  /// Names the archive in error messages.
  String get path;

  /// Replaces the archive with what [body] adds to its sink. Nothing changes
  /// when [body] fails.
  Future<void> write(Future<void> Function(Sink<List<int>> out) body);

  /// Opens the archive. Throws [CorruptionException] when there is none.
  Future<ArchiveSource> open();

  /// Deletes the archive if it exists.
  Future<void> delete();
}

/// An archive held in memory.
final class MemoryArchive implements Archive {
  /// Creates an archive holding [bytes], or nothing yet.
  MemoryArchive([this.bytes]);

  /// The archive, or null before [write].
  Uint8List? bytes;

  @override
  String get path => 'memory';

  @override
  Future<void> write(Future<void> Function(Sink<List<int>> out) body) async {
    final _BytesSink sink = _BytesSink();
    await body(sink);
    bytes = sink.builder.takeBytes();
  }

  @override
  Future<ArchiveSource> open() async {
    final Uint8List? bytes = this.bytes;
    if (bytes == null) {
      throw const CorruptionException('The archive is empty', path: 'memory');
    }
    return _BytesSource(bytes);
  }

  @override
  Future<void> delete() async => bytes = null;
}

final class _BytesSink implements Sink<List<int>> {
  final BytesBuilder builder = BytesBuilder(copy: false);

  @override
  void add(List<int> data) => builder.add(data);

  @override
  void close() {}
}

final class _BytesSource implements ArchiveSource {
  _BytesSource(this._bytes);

  final Uint8List _bytes;
  int _position = 0;

  @override
  int get length => _bytes.length;

  @override
  Future<Uint8List> read(int count) async {
    final int end = _position + count < length ? _position + count : length;
    final Uint8List chunk = Uint8List.sublistView(_bytes, _position, end);
    _position = end;
    return chunk;
  }

  @override
  Future<void> setPosition(int offset) async => _position = offset;

  @override
  Future<void> close() async {}
}

/// The platform services behind a database.
abstract interface class DatabaseHost {
  /// Whether databases and archives are files, with paths.
  bool get usesFiles;

  /// Whether an engine can run in a background isolate.
  bool get hasIsolates;

  /// One spelling for every way to write [path].
  String canonicalize(String path);

  /// Whether there is a database at [path].
  Future<bool> databaseExists(String path);

  /// Deletes the database at [path], keeping files that are not ReaxDB's.
  /// Returns false when there is none. Throws [DatabaseLockedException] when
  /// it is open.
  Future<bool> deleteDatabase(String path);

  /// Finishes or discards what a crash interrupted at [path], and creates
  /// the place the database lives in.
  Future<void> prepare(String path, String canonical);

  /// Takes the database at [canonical] exclusively. Throws
  /// [DatabaseLockedException] when something else holds it.
  Future<DatabaseSite> acquire(String canonical);

  /// The [StorageException] for a raw platform [error], or null when
  /// [error] is not one.
  StorageException? storageError(Object error, String? path);

  /// The archive in the file [path].
  Archive archiveAt(String path);

  /// An archive for the duration of a rekey of the database at [path].
  Archive temporaryArchive(String path);

  /// Follows links, so a restore replaces what [path] points to.
  Future<String> resolveRestoreTarget(String path);

  /// Throws unless [path] may receive a restored database: it must be absent
  /// or empty, or, with [overwrite], hold a ReaxDB database.
  Future<void> checkRestoreTarget(String path, {required bool overwrite});

  /// The path of a new database to restore into, before it replaces [path].
  String createStaging(String path);

  /// Moves the complete and closed database [staging] to [path].
  Future<void> installStaging(
    String staging,
    String path, {
    required bool overwrite,
  });

  /// Deletes [staging] after a failed restore.
  Future<void> discardStaging(String staging);

  /// Closes the log files that are inside the database at [path], which is
  /// about to be replaced, until the returned function is called.
  Future<void Function()> releaseLogFiles(String path, List<LogOutput> outputs);
}
