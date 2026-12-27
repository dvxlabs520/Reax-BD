/// A storage engine that keeps every entry in memory.
library;

import 'dart:async';
import 'dart:typed_data';

import '../../platform/database_host.dart' show DatabaseEngine;
import '../errors/exceptions.dart';
import '../util/byte_key.dart';
import 'memtable.dart';
import 'storage_engine.dart';
import 'sync_mode.dart';

/// Where a [MemoryEngine] makes its writes durable.
abstract interface class EntryLog {
  /// Stores [ops] atomically. Commits complete in the order they were
  /// called; one that fails has stored nothing.
  Future<void> commit(List<WriteOp> ops);

  /// Makes everything committed so far survive a power loss.
  Future<void> sync();

  /// Releases the log, after the commits already started.
  Future<void> close();
}

/// Every entry of a database in one sorted table, written through to an
/// [EntryLog].
///
/// Used in a browser, where reads cannot be synchronous or cheap: the whole
/// database is loaded when it opens and all reads are answered from memory.
/// A write is visible only once the log has it, so memory never holds
/// anything a reload would lose.
final class MemoryEngine implements DatabaseEngine {
  /// Creates an engine over the loaded [table], writing to [log], or kept
  /// in memory only without one.
  MemoryEngine(this.table, [this._log]);

  /// The entries. Holds no tombstones.
  final MemTable table;

  final EntryLog? _log;
  int _writes = 0;
  bool _closed = false;

  void _ensureOpen() {
    if (_closed) {
      throw const DatabaseClosedException('Storage engine is closed');
    }
  }

  @override
  Future<void> put(Uint8List key, Uint8List value) =>
      writeBatch(<WriteOp>[WriteOp.put(key, value)]);

  @override
  Future<void> delete(Uint8List key) =>
      writeBatch(<WriteOp>[WriteOp.delete(key)]);

  @override
  Future<void> writeBatch(List<WriteOp> ops, {int? transactionId}) async {
    _ensureOpen();
    if (ops.isEmpty) return;
    await _log?.commit(ops);
    for (final WriteOp op in ops) {
      final Uint8List? value = op.value;
      if (value == null) {
        table.remove(op.key);
      } else {
        table.put(op.key, value);
      }
    }
    _writes += ops.length;
  }

  @override
  Future<void> syncTo(SyncMode mode) async {
    _ensureOpen();
    if (mode == SyncMode.full) await _log?.sync();
  }

  @override
  Future<Uint8List?> get(Uint8List key) async {
    _ensureOpen();
    return table.lookup(key)?.value;
  }

  @override
  Future<List<Uint8List?>> getMany(List<Uint8List> keys) async {
    _ensureOpen();
    return <Uint8List?>[
      for (final Uint8List key in keys) table.lookup(key)?.value,
    ];
  }

  @override
  Stream<KeyValue> scan({
    Uint8List? startKey,
    Uint8List? endKey,
    int? limit,
    bool reverse = false,
  }) => scanChunks(
    startKey: startKey,
    endKey: endKey,
    limit: limit,
    reverse: reverse,
  ).expand((List<KeyValue> entries) => entries);

  @override
  Stream<KeyValue> scanRanges(List<KeyRange> ranges) =>
      scanRangeChunks(ranges).expand((List<KeyValue> entries) => entries);

  @override
  Stream<List<KeyValue>> scanChunks({
    Uint8List? startKey,
    Uint8List? endKey,
    int? limit,
    bool reverse = false,
  }) {
    _ensureOpen();
    if (limit != null && limit <= 0) {
      return const Stream<List<KeyValue>>.empty();
    }
    return _read(<MemTableCursor>[
      table.openCursor(
        startKey == null ? null : ByteKey(startKey),
        endKey == null ? null : ByteKey(endKey),
        reverse: reverse,
      ),
    ], limit: limit);
  }

  @override
  Stream<List<KeyValue>> scanRangeChunks(
    List<KeyRange> ranges, {
    int? limitHint,
  }) async* {
    _ensureOpen();
    yield* _read(<MemTableCursor>[
      for (final KeyRange range in ranges)
        table.openCursor(ByteKey(range.start), ByteKey(range.end)),
    ], first: limitHint);
  }

  /// The entries of [cursors], one after the other and never in the same
  /// list, up to [limit]. The first list has at most [first].
  static Stream<List<KeyValue>> _read(
    List<MemTableCursor> cursors, {
    int? limit,
    int? first,
  }) async* {
    int left = limit ?? -1;
    int size = first != null && first > 0 && first < memtableChunkEntries
        ? first
        : memtableChunkEntries;
    try {
      for (final MemTableCursor cursor in cursors) {
        while (true) {
          final List<KeyValue> entries = <KeyValue>[];
          while (entries.length < size && left != 0) {
            final MapEntry<ByteKey, MemTableValue>? entry = cursor.next();
            if (entry == null) break;
            entries.add(KeyValue(entry.key.bytes, entry.value.value!));
            left--;
          }
          if (entries.isEmpty) break;
          yield entries;
          size = memtableChunkEntries;
        }
      }
    } finally {
      for (final MemTableCursor cursor in cursors) {
        cursor.close();
      }
    }
  }

  @override
  Future<void> forEachOldestFirst(
    void Function(Uint8List key, Uint8List? value) visit,
  ) async {
    _ensureOpen();
    for (final MapEntry<ByteKey, MemTableValue> entry in table.entries) {
      visit(entry.key.bytes, entry.value.value);
    }
  }

  /// Nothing to do: every write is in the log already.
  @override
  Future<void> flush() async => _ensureOpen();

  /// Nothing to do: the log keeps no old versions.
  @override
  Future<void> compact() async => _ensureOpen();

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _log?.close();
  }

  @override
  StorageStats get stats => StorageStats(
    memtableEntries: table.entryCount,
    memtableSizeBytes: table.sizeBytes,
    immutableMemtableCount: 0,
    sstableCount: 0,
    sstableSizeBytes: _log == null
        ? 0
        : table.sizeBytes - table.entryCount * MemTable.entryOverheadBytes,
    levelTableCounts: const <int>[],
    lastSequenceNumber: _writes,
  );
}
