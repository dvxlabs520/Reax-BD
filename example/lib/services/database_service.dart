import 'dart:async';

import 'package:reaxdb_dart/reaxdb_dart.dart';

import 'database_turn.dart';
import 'storage_root_io.dart'
    if (dart.library.js_interop) 'storage_root_web.dart'
    as storage;

/// Resolves where the example keeps its databases and opens them.
///
/// Every demo screen owns its own database directory under a single example
/// root, so the demos never contend for the same on-disk lock and each screen
/// can close its database when it is disposed.
class DatabaseService {
  DatabaseService._();

  /// Name of the example root directory inside the application documents
  /// directory.
  static const String rootDirectoryName = 'reaxdb_example';

  /// Resolves the directory the example root lives in.
  ///
  /// Overridable so tests can point the example at a temporary directory
  /// instead of the platform's documents directory.
  static Future<String> Function() documentsPath = storage.documentsPath;

  /// Path of the example root: a directory, or a plain name on the web.
  static Future<String> rootPath() async =>
      storage.createRoot(await documentsPath(), rootDirectoryName);

  /// Path of the database named [name].
  static Future<String> pathFor(String name) async =>
      '${await rootPath()}/$name';

  /// Opens the database named [name] with the full [ReaxDB] API.
  ///
  /// ```dart
  /// final db = await ReaxDB.open(
  ///   path: '${documentsDirectory.path}/reaxdb_example/tasks',
  ///   syncMode: SyncMode.full,
  /// );
  /// ```
  static Future<ReaxDB> open(
    String name, {
    EncryptionConfig encryption = const EncryptionConfig.none(),
    SyncMode syncMode = SyncMode.full,
    bool keepInMemory = false,
    bool background = false,
    int schemaVersion = 1,
    FutureOr<void> Function(int from, int to, ReaxDB db)? onUpgrade,
  }) async => ReaxDB.open(
    path: await pathFor(name),
    encryption: encryption,
    syncMode: syncMode,
    keepInMemory: keepInMemory,
    background: background,
    schemaVersion: schemaVersion,
    onUpgrade: onUpgrade,
    loggerName: name,
  );

  /// Opens the database named [name] with the small key/value API.
  ///
  /// ReaxDB never derives a key from the database name: pass a real
  /// [EncryptionConfig] when the values need to be encrypted.
  static Future<SimpleReaxDB> openSimple(
    String name, {
    EncryptionConfig encryption = const EncryptionConfig.none(),
  }) async =>
      ReaxDB.simple(name, path: await pathFor(name), encryption: encryption);

  /// Runs [action], which opens and closes the database [name] by itself,
  /// after any earlier one with that name.
  ///
  /// A page can be left with such an action half done, and opened again.
  static Future<T> alone<T>(String name, Future<T> Function() action) async {
    final DatabaseTurn turn = await DatabaseTurn.take(name);
    try {
      return await action();
    } finally {
      turn.end();
    }
  }

  /// Deletes the database named [name], if there is one.
  ///
  /// The database must be closed first; a scratch database used by a demo is
  /// removed this way so the demo starts from a known state.
  static Future<void> delete(String name) async {
    await ReaxDB.deleteDatabase(await pathFor(name));
  }
}

/// Runs something a page does with its database, which is closed when the
/// page is left. What was not finished by then is given up.
Future<void> untilClosed(Future<void> Function() action) async {
  try {
    await action();
  } on DatabaseClosedException {
    // There is no page left to tell.
  }
}
