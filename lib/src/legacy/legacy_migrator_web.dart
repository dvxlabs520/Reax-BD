/// [LegacyMigration] in a browser, where no ReaxDB 1.x database can exist.
library;

import '../core/encryption/encryption_config.dart';
import '../core/errors/exceptions.dart';
import 'legacy_report.dart';

export 'legacy_report.dart';

/// Reads ReaxDB 1.x databases and migrates them into ReaxDB 2.x.
///
/// ReaxDB 1.x stored files and never ran in a browser, so here [detect]
/// finds nothing and [migrate] throws [UnsupportedApiException].
abstract final class LegacyMigration {
  /// Always null: there is no 1.x database in a browser.
  static Future<LegacyDatabaseInfo?> detect(String path) async => null;

  /// Nothing to do in a browser.
  static Future<void> recoverInterrupted(String path) async {}

  /// Always throws [UnsupportedApiException].
  static Future<MigrationReport> migrate({
    required String sourcePath,
    required String targetPath,
    String? legacyEncryptionKey,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    void Function(int migrated, int total)? onProgress,
  }) async => throw const UnsupportedApiException(
    'ReaxDB 1.x databases are directories of files, which a browser does not '
    'have.',
  );
}
