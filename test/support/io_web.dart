/// Stand-ins for `dart:io`: enough to name a database and clean up after it.
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/platform/indexed_db.dart';

Never _noFiles() =>
    throw UnsupportedError('This test uses files: give it testOn: "vm"');

/// A name for a place, without files in it.
class FileSystemEntity {
  FileSystemEntity(this.path);

  final String path;

  Future<bool> exists() => _noFiles();

  bool existsSync() => _noFiles();

  static bool isLinkSync(String path) => _noFiles();
}

/// A prefix that the databases of one test share.
class Directory extends FileSystemEntity {
  Directory(super.path);

  static final Directory systemTemp = Directory('');
  static int _next = 0;

  Directory createTempSync([String prefix = '']) =>
      Directory('$prefix${DateTime.now().microsecondsSinceEpoch}-${_next++}');

  Future<Directory> createTemp([String prefix = '']) async =>
      createTempSync(prefix);

  /// Asked before deleting it.
  @override
  bool existsSync() => true;

  @override
  Future<bool> exists() async => true;

  /// Deletes the databases under this path.
  Future<Directory> delete({bool recursive = false}) async {
    for (final String name in await databaseNames()) {
      if (name.startsWith('$path/')) await ReaxDB.deleteDatabase(name);
    }
    return this;
  }

  void deleteSync({bool recursive = false}) => delete();

  Future<Directory> create({bool recursive = false}) => _noFiles();

  void createSync({bool recursive = false}) => _noFiles();

  Directory renameSync(String to) => _noFiles();

  List<FileSystemEntity> listSync({bool recursive = false}) => _noFiles();

  Stream<FileSystemEntity> list({bool recursive = false}) => _noFiles();
}

/// Never works.
class File extends FileSystemEntity {
  File(super.path);

  Future<Uint8List> readAsBytes() => _noFiles();
  Uint8List readAsBytesSync() => _noFiles();
  Future<String> readAsString() => _noFiles();
  String readAsStringSync() => _noFiles();
  List<String> readAsLinesSync() => _noFiles();
  Future<File> writeAsString(String text) => _noFiles();
  Future<File> writeAsBytes(List<int> bytes) => _noFiles();
  void writeAsStringSync(String text) => _noFiles();
  void writeAsBytesSync(List<int> bytes) => _noFiles();
  void createSync({bool recursive = false}) => _noFiles();
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) => _noFiles();
  Future<int> length() => _noFiles();
  int lengthSync() => _noFiles();
  Future<FileSystemEntity> delete() => _noFiles();
  FileSystemEntity deleteSync() => _noFiles();
}

/// Never works.
class Link extends FileSystemEntity {
  Link(super.path);

  Future<Link> create(String target) => _noFiles();
  void createSync(String target) => _noFiles();
}

/// Never works.
class RandomAccessFile {
  Future<RandomAccessFile> close() => _noFiles();
}

enum FileMode { read, append, write }

/// Never thrown.
class FileSystemException implements Exception {}

/// No operating system in particular.
abstract final class Platform {
  static const bool isWindows = false;
  static const bool isMacOS = false;
  static const bool isLinux = false;
  static const Map<String, String> environment = <String, String>{};
  static String get resolvedExecutable => _noFiles();
}

/// Never works.
abstract final class Process {
  static Future<ProcessResult> run(String executable, List<String> arguments) =>
      _noFiles();
}

/// Never created.
class ProcessResult {
  int get exitCode => _noFiles();
  Object get stdout => _noFiles();
  Object get stderr => _noFiles();
}

/// No process.
int get pid => _noFiles();

/// Never works.
abstract final class Isolate {
  static Future<T> run<T>(Future<T> Function() body) => _noFiles();
}

/// Never works.
class FileLogOutput extends LogOutput {
  FileLogOutput(String path) {
    _noFiles();
  }

  @override
  Future<void> write(
    LogLevel level,
    String message, {
    Map<String, dynamic>? metadata,
  }) => _noFiles();

  @override
  Future<void> close() => _noFiles();
}

final Map<String, Uint8List> _archives = <String, Uint8List>{};

/// Exports [db] with `exportToBytes`, to be found again under [path].
Future<int> exportArchive(
  ReaxDB db,
  String path, {
  EncryptionConfig encryption = const EncryptionConfig.none(),
}) async {
  _archives[path] = await db.exportToBytes(encryption: encryption);
  int entries = 0;
  await for (final String _ in db.keys()) {
    entries++;
  }
  return entries;
}

/// Everything stored for the database at [path], as Latin-1 text.
Future<String> storedText(String path) async {
  final StringBuffer text = StringBuffer();
  final IndexedDatabase database = (await IndexedDatabase.open(
    path,
    create: false,
  ))!;
  await database.load((Uint8List key, Uint8List value) {
    text
      ..write(latin1.decode(key))
      ..write(latin1.decode(value));
  });
  database.close();
  return text.toString();
}

/// The names of the databases directly under [root].
Future<List<String>> namesIn(Directory root) async => <String>[
  for (final String name in await databaseNames())
    if (name.startsWith('${root.path}/')) name.substring(root.path.length + 1),
];

/// Whether there is anything at [path].
Future<bool> somethingAt(String path) async =>
    (await databaseNames()).contains(path);

/// The bytes of an archive written by [exportArchive].
Future<Uint8List> readArchive(String path) async =>
    Uint8List.fromList(_archives[path]!);

/// Replaces the archive at [path], to damage it.
Future<void> writeArchive(String path, Uint8List bytes) async =>
    _archives[path] = bytes;

/// Restores an archive written by [exportArchive] with `importFromBytes`.
Future<ReaxDB> importArchive({
  required String archivePath,
  required String path,
  EncryptionConfig encryption = const EncryptionConfig.none(),
  EncryptionConfig? archiveEncryption,
  bool overwrite = false,
}) => ReaxDB.importFromBytes(
  _archives[archivePath]!,
  path: path,
  encryption: encryption,
  archiveEncryption: archiveEncryption,
  overwrite: overwrite,
);

/// The paths of the databases in this browser profile.
Future<List<String>> databaseNames() async {
  const String prefix = 'reaxdb:';
  final List<_DatabaseInfo> all = (await _indexedDB.databases().toDart).toDart;
  return <String>[
    for (final _DatabaseInfo info in all)
      if (info.name.startsWith(prefix)) info.name.substring(prefix.length),
  ];
}

@JS('indexedDB')
external _Factory get _indexedDB;

extension type _Factory._(JSObject _) implements JSObject {
  external JSPromise<JSArray<_DatabaseInfo>> databases();
}

extension type _DatabaseInfo._(JSObject _) implements JSObject {
  external String get name;
}
