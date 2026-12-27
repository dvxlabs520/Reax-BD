import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// The folder where the app can keep its files.
Future<String> documentsPath() async =>
    (await getApplicationDocumentsDirectory()).path;

/// Creates the folder [name] inside [documents] and returns its path.
Future<String> createRoot(String documents, String name) async {
  final Directory root = Directory(p.join(documents, name));
  await root.create(recursive: true);
  return root.path;
}
