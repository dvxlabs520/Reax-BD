/// The real thing, for `io.dart`.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';

export 'dart:io';
export 'dart:isolate' show Isolate;

export 'package:reaxdb_dart/reaxdb_dart_io.dart';

/// Everything stored for the database at [path], as Latin-1 text.
Future<String> storedText(String path) async {
  final StringBuffer text = StringBuffer();
  await for (final FileSystemEntity entity in Directory(
    path,
  ).list(recursive: true)) {
    if (entity is File) text.write(latin1.decode(await entity.readAsBytes()));
  }
  return text.toString();
}

/// Exports [db] to the file [path].
Future<int> exportArchive(
  ReaxDB db,
  String path, {
  EncryptionConfig encryption = const EncryptionConfig.none(),
}) => db.exportTo(path, encryption: encryption);

/// The names of everything directly under [root].
Future<List<String>> namesIn(Directory root) async => <String>[
  await for (final FileSystemEntity entity in root.list())
    entity.uri.pathSegments.lastWhere((String s) => s.isNotEmpty),
];

/// Whether there is anything at [path].
Future<bool> somethingAt(String path) => Directory(path).exists();

/// The bytes of the archive at [path].
Future<Uint8List> readArchive(String path) => File(path).readAsBytes();

/// Replaces the archive at [path], to damage it.
Future<void> writeArchive(String path, Uint8List bytes) =>
    File(path).writeAsBytes(bytes);

/// Restores the archive in the file [archivePath].
Future<ReaxDB> importArchive({
  required String archivePath,
  required String path,
  EncryptionConfig encryption = const EncryptionConfig.none(),
  EncryptionConfig? archiveEncryption,
  bool overwrite = false,
}) => ReaxDB.importFrom(
  archivePath: archivePath,
  path: path,
  encryption: encryption,
  archiveEncryption: archiveEncryption,
  overwrite: overwrite,
);
