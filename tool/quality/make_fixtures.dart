/// Creates the compatibility fixtures of released versions.
///
///     dart run tool/quality/make_fixtures.dart 2.7.0 [more versions]
///
/// Run it once for every version after it is published, and commit the
/// result: `test/quality/compatibility_test.dart` opens every fixture with
/// the current code. A fixture that exists is never changed, because it
/// stands for the files users have.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

Future<void> main(List<String> versions) async {
  for (final String version in versions) {
    final File out = File('test/fixtures/compat/$version.json.gz');
    if (out.existsSync()) {
      stdout.writeln('$version: exists, left as it is');
      continue;
    }
    final Directory work = Directory.systemTemp.createTempSync('reaxdb_fix_');
    try {
      File(p.join(work.path, 'pubspec.yaml')).writeAsStringSync(
        'name: fixture\n'
        "environment: {sdk: '>=3.12.0 <4.0.0'}\n"
        'dependencies: {reaxdb_dart: $version}\n',
      );
      File(
        'tool/quality/fixture_writer.dart',
      ).copySync(p.join(work.path, 'writer.dart'));
      final Directory data = Directory(p.join(work.path, 'data'))..createSync();
      _run(work.path, <String>['pub', 'get']);
      _run(work.path, <String>['run', 'writer.dart', data.path]);
      final Map<String, String> files = <String, String>{
        for (final File file
            in data.listSync(recursive: true).whereType<File>().toList()
              ..sort((File a, File b) => a.path.compareTo(b.path)))
          p.posix.joinAll(p.split(p.relative(file.path, from: data.path))):
              base64Encode(file.readAsBytesSync()),
      };
      out.parent.createSync(recursive: true);
      out.writeAsBytesSync(
        GZipCodec(level: 9).encode(utf8.encode(jsonEncode(files))),
      );
      stdout.writeln('$version: ${files.length} files, ${out.lengthSync()} B');
    } finally {
      work.deleteSync(recursive: true);
    }
  }
}

void _run(String directory, List<String> arguments) {
  final ProcessResult result = Process.runSync(
    Platform.resolvedExecutable,
    arguments,
    workingDirectory: directory,
  );
  if (result.exitCode != 0) {
    throw StateError(
      'dart ${arguments.join(' ')} failed:\n'
      '${result.stdout}\n${result.stderr}',
    );
  }
}
