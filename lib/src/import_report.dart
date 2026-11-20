/// Results of `ReaxDB.importEntries`.
library;

/// One entry that could not be imported, and why.
final class ImportFailure {
  /// Creates a failure for [key].
  const ImportFailure(this.key, this.error);

  /// The key of the entry.
  final String key;

  /// What went wrong, typically an `InvalidKeyException` or a
  /// `SerializationException`.
  final Object error;

  @override
  String toString() => 'ImportFailure($key: $error)';
}

/// What an import did. Also reported while it runs, as progress.
final class ImportReport {
  /// Creates a report.
  const ImportReport({
    required this.imported,
    required this.skipped,
    required this.failed,
    required this.failures,
    required this.elapsed,
  });

  /// Entries written.
  final int imported;

  /// Entries left out because their key already existed (`skipExisting`).
  final int skipped;

  /// Entries that could not be written.
  final int failed;

  /// The first [ImportReport.maxRecordedFailures] failures, in order.
  /// [failed] counts all of them.
  final List<ImportFailure> failures;

  /// Time spent so far.
  final Duration elapsed;

  /// Entries read from the source: imported, skipped or failed.
  int get processed => imported + skipped + failed;

  /// Whether every entry was imported or skipped.
  bool get isComplete => failed == 0;

  /// How many failures a report keeps in [failures], so a huge import with
  /// many bad entries does not hold them all in memory.
  static const int maxRecordedFailures = 1000;

  @override
  String toString() =>
      'ImportReport(imported: $imported, skipped: $skipped, failed: $failed, '
      'elapsed: ${elapsed.inMilliseconds} ms)';
}
