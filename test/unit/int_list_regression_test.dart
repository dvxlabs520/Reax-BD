import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';
import '../support/temp_dir.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_int_list_');
  });

  tearDown(() async {
    await ReaxDB.closeAll();
    await deleteTempDirectory(root);
  });

  for (final bool memory in <bool>[false, true]) {
    test('a list of ints outside 0..255 is never truncated '
        '(keepInMemory: $memory)', () async {
      ReaxDB db = await ReaxDB.open(
        path: '${root.path}/db',
        keepInMemory: memory,
      );
      await db.put('scores', <int>[1000, -1, 256, 7]);
      await db.put('bytes', <int>[0, 7, 255]);
      await db.put('typed', Uint8List.fromList(<int>[1, 2, 3]));
      await db.close();

      db = await ReaxDB.open(path: '${root.path}/db', keepInMemory: memory);
      expect(await db.get<List<dynamic>>('scores'), <int>[1000, -1, 256, 7]);
      // Byte-range lists are still stored compactly, as bytes.
      expect(await db.get<Object>('bytes'), isA<Uint8List>());
      expect(await db.get<List<int>>('bytes'), <int>[0, 7, 255]);
      expect(await db.get<Uint8List>('typed'), <int>[1, 2, 3]);
    });
  }
}
