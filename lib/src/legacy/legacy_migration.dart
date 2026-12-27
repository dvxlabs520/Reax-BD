/// Migration of ReaxDB 1.x databases, for the platform this is compiled for.
///
/// ReaxDB 1.x never ran in a browser, so there is nothing to migrate there.
library;

export 'legacy_migrator.dart'
    if (dart.library.js_interop) 'legacy_migrator_web.dart'
    show LegacyDatabaseInfo, LegacyMigration, MigrationReport;
