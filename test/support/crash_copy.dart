import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// Copies the database files in [from] to [to] as they are now, which is
/// what a killed process leaves.
///
/// Synchronous, so nothing in this isolate changes them meanwhile. The
/// isolate that builds tables can: when it removes a file halfway, the copy
/// starts over.
void copyAsKilled(String from, String to) {
  for (int attempt = 1; ; attempt++) {
    final Directory target = Directory(to)..createSync(recursive: true);
    try {
      for (final FileSystemEntity e in Directory(
        from,
      ).listSync(recursive: true)) {
        final String path = p.join(to, p.relative(e.path, from: from));
        if (e is Directory) Directory(path).createSync(recursive: true);
        if (e is File && !p.basename(path).startsWith('LOCK')) {
          final Uint8List bytes = e.readAsBytesSync();
          File(path)
            ..createSync(recursive: true)
            ..writeAsBytesSync(bytes);
        }
      }
      return;
    } on PathNotFoundException {
      if (attempt == 1000) rethrow;
      target.deleteSync(recursive: true);
    }
  }
}
