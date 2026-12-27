/// What a ReaxDB 1.x migration found and did.
library;

/// Describes a database directory written by ReaxDB 1.x.
final class LegacyDatabaseInfo {
  /// Creates a description of a 1.x database directory.
  const LegacyDatabaseInfo({
    required this.path,
    required this.detectedVersion,
    required this.sstableFileCount,
    required this.walFileCount,
    required this.looksEncrypted,
    required this.estimatedEntryCount,
  });

  /// Directory that holds the 1.x database.
  final String path;

  /// The format family recognised. ReaxDB 1.x wrote no version marker at all,
  /// so every 1.x database is reported as `'1.x'`.
  final String detectedVersion;

  /// Number of `.sst` files under `<path>/lsm`.
  final int sstableFileCount;

  /// Number of `.wal` files under `<path>/wal`.
  final int walFileCount;

  /// Whether the stored values look encrypted.
  ///
  /// This is a heuristic, and it has to be: ReaxDB 1.x recorded nothing about
  /// encryption on disk. Every plaintext 1.x value starts with a type marker
  /// followed by a length that must match the record size exactly, so the
  /// heuristic samples up to 32 live values and reports `true` when none of
  /// them satisfies that envelope. An empty database reports `false`.
  final bool looksEncrypted;

  /// Number of live (non-deleted) keys found by merging the SSTable levels
  /// and the write-ahead log.
  ///
  /// This is exact for a healthy database and a lower bound for a damaged
  /// one; it is called an estimate because unreadable records are excluded.
  final int estimatedEntryCount;

  @override
  String toString() =>
      'LegacyDatabaseInfo(path: $path, version: $detectedVersion, '
      'sstables: $sstableFileCount, wal: $walFileCount, '
      'encrypted: $looksEncrypted, entries: $estimatedEntryCount)';
}

/// The outcome of migrating a ReaxDB 1.x database.
final class MigrationReport {
  /// Creates a migration report.
  const MigrationReport({
    required this.entriesMigrated,
    required this.entriesSkipped,
    required this.tombstonesApplied,
    required this.warnings,
    required this.elapsed,
    required this.backupPath,
  });

  /// Number of key/value pairs written into the new database.
  final int entriesMigrated;

  /// Number of records that could not be migrated.
  ///
  /// Every skipped record is also described in [warnings]. Nothing is ever
  /// dropped silently; a record is counted here when it is unreadable, when
  /// its value fails to decrypt or decode, or when its key is not usable as a
  /// 2.x key.
  final int entriesSkipped;

  /// Number of keys whose newest 1.x record was a tombstone, and which were
  /// therefore intentionally not migrated.
  final int tombstonesApplied;

  /// Anomalies observed while reading the 1.x database.
  final List<String> warnings;

  /// Wall clock duration of the migration.
  final Duration elapsed;

  /// Directory holding the untouched original 1.x files.
  ///
  /// The source is always preserved and never deleted.
  final String backupPath;

  /// Whether anything at all needed reporting.
  bool get isClean => entriesSkipped == 0 && warnings.isEmpty;

  @override
  String toString() =>
      'MigrationReport(migrated: $entriesMigrated, skipped: $entriesSkipped, '
      'tombstones: $tombstonesApplied, warnings: ${warnings.length}, '
      'elapsed: $elapsed, backup: $backupPath)';
}
