/// The total order of values and the bytes of an index must agree, or a query
/// answers one thing with an index and another without it.
library;

import 'dart:math';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/indexing/secondary_index.dart';
import 'package:test/test.dart';

import '../support/io.dart';
import '../support/temp_dir.dart';

void main() {
  // Halves of surrogate pairs, whole ones, and what sorts around them.
  const List<String> pieces = <String>[
    '', 'a', '\u0000', '\uD7FF', '\uD83D', '\uD83E', '\uDE00', '\uD83D\uDE00',
    '\uE000', '\uFEFF', '\uFFFC', '\uFFFD', '\uFFFE', '\uFFFF', //
    '\u{10FFFF}',
  ];
  String text(Random random) => <String>[
    for (int i = random.nextInt(4); i >= 0; i--)
      pieces[random.nextInt(pieces.length)],
  ].join();
  Object? value(Random random, [int depth = 0]) =>
      switch (random.nextInt(depth > 1 ? 2 : 5)) {
        3 => <Object?>[
          for (int i = random.nextInt(3); i > 0; i--) value(random, depth + 1),
        ],
        4 => <String, Object?>{
          for (int i = random.nextInt(3); i > 0; i--)
            text(random): value(random, depth + 1),
        },
        _ => text(random),
      };

  test('an order, and the one of the encodings', () {
    final Random random = Random(7);
    for (int round = 0; round < 20000; round++) {
      final Object? a = value(random);
      final Object? b = value(random);
      final Object? c = value(random);
      final int ab = compareValues(a, b).sign;
      final int encoded = compareBytes(
        IndexValueCodec.encodeValue(a),
        IndexValueCodec.encodeValue(b),
      ).sign;
      if (encoded != 0) expect(ab, encoded, reason: '$a and $b');
      expect(compareValues(b, a).sign, -ab);
      expect(compareValues(a, a), 0);
      if (ab <= 0 && compareValues(b, c) <= 0) {
        expect(compareValues(a, c), lessThanOrEqualTo(0));
      }
    }
  });

  test('queries answer the same with an index', () async {
    final Directory root = await Directory.systemTemp.createTemp('reaxdb_o_');
    addTearDown(() => deleteTempDirectory(root));
    addTearDown(ReaxDB.closeAll);
    final Random random = Random(3);
    final ReaxDB db = await ReaxDB.open(path: '${root.path}/db');
    await db.putBatch(<String, Object?>{
      for (int i = 0; i < 300; i++)
        'u:$i': <String, dynamic>{'x': value(random)},
    });
    final List<Object?> bounds = <Object?>[
      for (int i = 0; i < 80; i++) value(random),
    ];
    Future<List<Object?>> answers() async => <Object?>[
      for (final Object? bound in bounds) ...<int>[
        await db.query('u').whereEquals('x', bound).count(),
        await db.query('u').whereGreaterThan('x', bound).count(),
        await db.query('u').whereLessThan('x', bound).count(),
        await db.query('u').whereIn('x', <Object?>[bound, 'a']).count(),
      ],
    ];
    final List<Object?> scanned = await answers();
    await db.createIndex('u', <String>['x']);
    expect(await answers(), scanned);
  });

  test('strings that differ in half of a pair are different', () async {
    final Directory root = await Directory.systemTemp.createTemp('reaxdb_o_');
    addTearDown(() => deleteTempDirectory(root));
    addTearDown(ReaxDB.closeAll);
    final ReaxDB db = await ReaxDB.open(path: '${root.path}/db');
    await db.createIndex('u', <String>['x'], unique: true);
    await db.put('u:1', <String, dynamic>{
      'x': <String>['\uD83D'],
    });
    await db.put('u:2', <String, dynamic>{
      'x': <String>['\uD83E'],
    });
    await db.put('u:3', <String, dynamic>{
      'x': <String, dynamic>{'\uD83D': 1},
    });
    await db.put('u:4', <String, dynamic>{
      'x': <String, dynamic>{'\uD83E': 1},
    });
    await expectLater(
      db.put('u:5', <String, dynamic>{
        'x': <String>['\uD83E'],
      }),
      throwsA(isA<UniqueConstraintException>()),
    );
  });

  test('a query of a closed database fails in every mode', () async {
    for (final bool memory in <bool>[false, true]) {
      final Directory root = await Directory.systemTemp.createTemp('reaxdb_o_');
      addTearDown(() => deleteTempDirectory(root));
      final ReaxDB db = await ReaxDB.open(
        path: '${root.path}/db',
        keepInMemory: memory,
      );
      await db.put('u:1', <String, dynamic>{'x': 1});
      final QueryBuilder all = db.query('u');
      final QueryBuilder one = db.query('u').whereEquals('x', 1);
      await db.close();
      for (final QueryBuilder query in <QueryBuilder>[all, one]) {
        await expectLater(
          query.find(),
          throwsA(isA<DatabaseClosedException>()),
        );
      }
    }
  });
}
