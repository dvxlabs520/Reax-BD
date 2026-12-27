/// Storage engine contract shared by all higher layers.
library;

import 'dart:typed_data';

/// A single mutation applied through [StorageEngine.writeBatch].
final class WriteOp {
  /// Creates a put operation for [key] = [value].
  WriteOp.put(this.key, Uint8List this.value);

  /// Creates a delete (tombstone) operation for [key].
  WriteOp.delete(this.key) : value = null;

  /// The key being written.
  final Uint8List key;

  /// The value for a put, or null for a delete.
  final Uint8List? value;

  /// Whether this operation deletes [key].
  bool get isDelete => value == null;
}

/// A key/value pair yielded by [StorageEngine.scan].
final class KeyValue {
  /// Creates a key/value pair.
  const KeyValue(this.key, this.value);

  /// The key bytes.
  final Uint8List key;

  /// The value bytes. May be empty; never represents a tombstone.
  final Uint8List value;
}

/// A range of keys: [start] inclusive, [end] exclusive.
typedef KeyRange = ({Uint8List start, Uint8List end});

/// Point-in-time counters describing engine state.
final class StorageStats {
  /// Creates a stats snapshot.
  const StorageStats({
    required this.memtableEntries,
    required this.memtableSizeBytes,
    required this.immutableMemtableCount,
    required this.sstableCount,
    required this.sstableSizeBytes,
    required this.levelTableCounts,
    required this.lastSequenceNumber,
  });

  /// Entries (including tombstones) in the active memtable.
  final int memtableEntries;

  /// Approximate bytes held by the active memtable.
  final int memtableSizeBytes;

  /// Memtables sealed but not yet flushed to disk.
  final int immutableMemtableCount;

  /// Total SSTables across all levels.
  final int sstableCount;

  /// Total bytes of SSTable data across all levels.
  final int sstableSizeBytes;

  /// Number of SSTables per level, index 0 first.
  final List<int> levelTableCounts;

  /// Highest write-ahead-log sequence number assigned.
  final int lastSequenceNumber;
}

/// Most entries of a memtable that a scan gives in one list.
const int memtableChunkEntries = 256;

/// Durable ordered key/value storage.
///
/// All methods throw `DatabaseClosedException` after [close]. Keys and values
/// are opaque byte strings; ordering is lexicographic by unsigned byte.
abstract interface class StorageEngine {
  /// Durably stores [key] = [value]. Zero-length values are legal data.
  Future<void> put(Uint8List key, Uint8List value);

  /// Returns the value for [key], or null if absent or deleted.
  Future<Uint8List?> get(Uint8List key);

  /// Durably deletes [key]. Deleting an absent key is a no-op.
  Future<void> delete(Uint8List key);

  /// Applies [ops] atomically: after a crash either all or none are visible.
  ///
  /// [transactionId] tags the batch's WAL records for diagnostics; atomicity
  /// holds regardless.
  Future<void> writeBatch(List<WriteOp> ops, {int? transactionId});

  /// Ordered iteration over live entries.
  ///
  /// [startKey] is inclusive and [endKey] exclusive; null means unbounded.
  /// [limit] caps the number of results. When [reverse] is true, iteration
  /// runs from high keys to low (bounds keep their meaning). Tombstones are
  /// honored and the newest version of each key wins.
  Stream<KeyValue> scan({
    Uint8List? startKey,
    Uint8List? endKey,
    int? limit,
    bool reverse = false,
  });

  /// Yields the live entries of every range of [ranges], one range after the
  /// other, each in ascending key order.
  ///
  /// Unlike one [scan] per range, all of them show the same moment: the one
  /// when the stream starts being listened to. An entry moved from one range
  /// to another meanwhile is therefore never missed.
  Stream<KeyValue> scanRanges(List<KeyRange> ranges);

  /// [scan] in lists of entries, none of them empty: a stream event for
  /// every entry costs more than reading it.
  Stream<List<KeyValue>> scanChunks({
    Uint8List? startKey,
    Uint8List? endKey,
    int? limit,
    bool reverse = false,
  });

  /// [scanRanges] in lists of entries, none of them empty. One list never
  /// has entries of two ranges. [limitHint], the number of entries the
  /// caller expects to need, only sizes the first reads.
  Stream<List<KeyValue>> scanRangeChunks(
    List<KeyRange> ranges, {
    int? limitHint,
  });

  /// [get] of every one of [keys], in their order, all as of the same
  /// moment.
  Future<List<Uint8List?>> getMany(List<Uint8List> keys);

  /// Persists the active memtable to disk and checkpoints the WAL.
  Future<void> flush();

  /// Runs compaction until no level exceeds its size target.
  Future<void> compact();

  /// Flushes and closes the engine. Safe to call more than once.
  Future<void> close();

  /// Current engine counters.
  StorageStats get stats;
}
