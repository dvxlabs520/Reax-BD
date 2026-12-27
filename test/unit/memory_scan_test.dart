/// Going through a database kept in memory, and choosing between an index
/// and going through everything.
library;

import 'dart:collection';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/cache/memory_store.dart';
import 'package:test/test.dart';

import '../support/io.dart';

/// Entries as values that can be compared: two maps are never `==`.
List<Object?> _plain(Iterable<ReaxEntry<Object?>> entries) => <Object?>[
  for (final ReaxEntry<Object?> entry in entries)
    <Object?>[entry.key, entry.value, entry.expiresAt],
];

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_memory_scan_');
  });

  tearDown(() async {
    await ReaxDB.closeAll();
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<ReaxDB> open(String name, {bool memory = true}) => ReaxDB.open(
    path: p.join(root.path, name),
    keepInMemory: memory,
    syncMode: SyncMode.none,
  );

  group('MemoryStore', () {
    test('entries and countBetween match a sorted list', () {
      for (int seed = 0; seed < 40; seed++) {
        final Random random = Random(seed);
        final MemoryStore store = MemoryStore();
        final Map<String, int> reference = <String, int>{};
        String key() => '${random.nextInt(seed.isEven ? 60 : 9000)}';
        for (int round = 0; round < 6; round++) {
          for (int i = random.nextInt(2500); i > 0; i--) {
            final String k = key();
            if (random.nextInt(3) == 0) {
              store.remove(k);
              reference.remove(k);
            } else {
              store.put(k, i, null);
              reference[k] = i;
            }
          }
          for (int q = 0; q < 8; q++) {
            final String? start = random.nextBool() ? key() : null;
            final String? end = random.nextBool() ? key() : null;
            final bool reverse = random.nextBool();
            final List<String> keys =
                reference.keys
                    .where(
                      (String k) =>
                          (start == null || k.compareTo(start) >= 0) &&
                          (end == null || k.compareTo(end) < 0),
                    )
                    .toList()
                  ..sort();
            expect(store.countBetween(start, end), keys.length);
            final List<MemoryEntry> entries = <MemoryEntry>[
              ...store.entries(start, end, reverse: reverse),
            ];
            expect(
              entries.map((MemoryEntry e) => e.key),
              reverse ? keys.reversed : keys,
              reason: 'seed $seed, $start to $end, reverse $reverse',
            );
            for (final MemoryEntry entry in entries) {
              expect(entry.value, reference[entry.key]);
            }
          }
        }
      }
    });

    test('changing the store while going through it', () {
      for (int seed = 0; seed < 300; seed++) {
        final Random random = Random(seed);
        final MemoryStore store = MemoryStore();
        String key(int i) => 'k${i.toString().padLeft(5, '0')}';
        final int size = 1 + random.nextInt(3000);
        for (int i = 0; i < size; i++) {
          store.put(key(i * 2), i, null);
        }
        final bool reverse = random.nextBool();
        // Never touched below, so they must all be seen.
        final Set<String> untouched = <String>{
          for (int i = 0; i < size; i++) key(i * 2),
        };
        final List<String> seen = <String>[];
        for (final MemoryEntry entry in store.entries(
          null,
          null,
          reverse: reverse,
        )) {
          seen.add(entry.key);
          if (random.nextInt(20) != 0) continue;
          for (int i = random.nextInt(30); i > 0; i--) {
            final int n = random.nextInt(size * 2);
            if (random.nextBool()) {
              store.put(key(n), 'new', null);
            } else {
              store.remove(key(n));
              untouched.remove(key(n));
            }
          }
          if (random.nextInt(200) == 0) {
            store.clear();
            untouched.removeWhere((String k) => !seen.contains(k));
          }
        }
        final List<String> sorted = seen.toSet().toList()..sort();
        expect(
          seen,
          reverse ? sorted.reversed : sorted,
          reason: 'seed $seed: in order and never twice',
        );
        expect(seen, containsAll(untouched), reason: 'seed $seed');
      }
    });

    test('a snapshot keeps the values of its moment', () {
      final MemoryStore store = MemoryStore()..put('a', 1, null);
      final List<MemoryEntry> before = store.snapshot(
        null,
        null,
        now: DateTime.now(),
      );
      store
        ..put('a', 2, DateTime(2000))
        ..put('b', 3, null);
      expect(before.single.value, 1);
      expect(before.single.expiresAt, isNull);
      store.remove('a');
      expect(before.single.value, 1);
    });
  });

  group('scanSync', () {
    test(
      'gives what scan gives, in both orders and with every bound',
      () async {
        final ReaxDB db = await open('same');
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 50; i++) 'a:${i.toString().padLeft(3, '0')}': i,
          'b:1': <String, Object?>{'n': 1},
          'b:2': null,
        });
        await db.put('gone', 1, ttl: const Duration(milliseconds: 1));
        await db.put('stays', 1, ttl: const Duration(hours: 1));
        await Future<void>.delayed(const Duration(milliseconds: 20));

        for (final bool reverse in <bool>[false, true]) {
          for (final int? limit in <int?>[null, 0, 1, 7, 1000]) {
            for (final (String? start, String? end) in <(String?, String?)>[
              (null, null),
              ('a:010', 'a:020'),
              ('a:020', 'a:010'),
              ('b', null),
              (null, 'a:005'),
            ]) {
              expect(
                _plain(
                  db.scanSync<Object?>(
                    startKey: start,
                    endKey: end,
                    limit: limit,
                    reverse: reverse,
                  ),
                ),
                _plain(
                  await db
                      .scan<Object?>(
                        startKey: start,
                        endKey: end,
                        limit: limit,
                        reverse: reverse,
                      )
                      .toList(),
                ),
              );
            }
            expect(
              _plain(
                db.scanPrefixSync<Object?>(
                  'a:',
                  limit: limit,
                  reverse: reverse,
                ),
              ),
              _plain(
                await db
                    .scanPrefix<Object?>('a:', limit: limit, reverse: reverse)
                    .toList(),
              ),
            );
          }
        }
        expect(await db.range<int>('a:000', 'a:003'), hasLength(3));
      },
      testOn: 'vm',
    );

    test('changing what it gives never changes what is stored', () async {
      final ReaxDB db = await open('changes');
      await db.put('d:1', <String, Object?>{
        'tags': <String>['a'],
      });
      for (final ReaxEntry<Map<String, dynamic>> entry
          in db.scanSync<Map<String, dynamic>>()) {
        (entry.value['tags'] as List<dynamic>).add('b');
        entry.value['new'] = 1;
      }
      expect(db.getSync<Map<String, dynamic>>('d:1'), <String, Object?>{
        'tags': <String>['a'],
      });
    });

    test('writing inside the loop is allowed', () async {
      final ReaxDB db = await open('writes');
      await db.putBatch(<String, Object?>{
        for (int i = 0; i < 20; i++) 'k${10 + i}': i,
      });
      int seen = 0;
      for (final ReaxEntry<int> entry in db.scanPrefixSync<int>('k')) {
        seen++;
        await db.delete(entry.key);
        await db.put('a$seen', seen);
      }
      expect(seen, 20);
      expect(db.scanPrefixSync<int>('k'), isEmpty);
      expect(db.scanPrefixSync<int>('a'), hasLength(20));
    });

    test('needs keepInMemory, an open database and a valid key', () async {
      final ReaxDB disk = await open('disk', memory: false);
      expect(disk.scanSync<Object?>, throwsA(isA<UnsupportedApiException>()));
      expect(
        () => disk.scanPrefixSync<Object?>('a'),
        throwsA(isA<UnsupportedApiException>()),
      );
      final ReaxDB db = await open('memory');
      expect(
        () => db.scanPrefixSync<Object?>(''),
        throwsA(isA<InvalidKeyException>()),
      );
      expect(
        () => db.scanSync<Object?>(startKey: '\u0000x'),
        throwsA(isA<InvalidKeyException>()),
      );
      await db.put('a', 'text');
      expect(
        () => db.scanSync<int>().toList(),
        throwsA(isA<SerializationException>()),
      );
      await db.close();
      expect(db.scanSync<Object?>, throwsA(isA<DatabaseClosedException>()));
    });

    test(
      'closing the database in the middle is an error, not the end',
      () async {
        final ReaxDB db = await open('scan_closed');
        await db.putBatch(<String, Object?>{'a': 1, 'b': 2, 'c': 3});
        final Iterable<ReaxEntry<int>> entries = db.scanSync<int>();
        final Iterator<ReaxEntry<int>> loop = entries.iterator;
        expect(loop.moveNext(), isTrue);
        await db.close();
        expect(loop.moveNext, throwsA(isA<DatabaseClosedException>()));
        expect(entries.toList, throwsA(isA<DatabaseClosedException>()));
      },
    );

    test('a value can be read as the class of map that it was', () async {
      final ReaxDB db = await open('linked');
      await db.put('m', <String, Object?>{'a': 1});
      expect(await db.get<LinkedHashMap<String, dynamic>>('m'), <String, int>{
        'a': 1,
      });
      expect(
        () => db.getSync<Set<int>>('m'),
        throwsA(
          isA<SerializationException>().having(
            (SerializationException e) => e.message,
            'message',
            isNot(contains('CopyOnWrite')),
          ),
        ),
      );
    });
  });

  test('queries give the same in memory, on disk and without index', () async {
    // Large enough for an index to be given up for going through everything
    // in some of the queries, and not in others.
    const int size = 3000;
    final Random random = Random(17);
    final Map<String, Object?> documents = <String, Object?>{
      for (int i = 0; i < size; i++)
        'd:${random.nextInt(1 << 30)}': <String, Object?>{
          'group': 'g${i % 3}',
          'rare': 'r${i % 700}',
          'score': i % 50 == 0 ? null : (i.isEven ? i % 90 : (i % 90) + 0.5),
          'nested': <String, Object?>{'n': i % 4},
        },
    };
    final List<ReaxDB> databases = <ReaxDB>[
      await open('q_disk', memory: false),
      await open('q_memory'),
      await open('q_plain'),
    ];
    for (final ReaxDB db in databases) {
      await db.putBatch(documents);
    }
    for (final ReaxDB db in databases.take(2)) {
      await db.createIndex('d', <String>['group']);
      await db.createIndex('d', <String>['rare']);
      await db.createIndex('d', <String>['score']);
      await db.createIndex('d', <String>['group', 'score']);
    }

    final List<QueryBuilder Function(QueryBuilder)> filters =
        <QueryBuilder Function(QueryBuilder)>[
          (q) => q.whereEquals('group', 'g1'),
          (q) => q.whereEquals('rare', 'r5'),
          (q) => q.whereEquals('group', 'none'),
          (q) => q.whereGreaterThan('score', 40),
          (q) => q.whereGreaterThanOrEqual('score', 40),
          (q) => q.whereLessThan('score', 3),
          (q) => q.whereLessThanOrEqual('score', 40),
          (q) => q.whereEquals('score', 40),
          (q) => q.whereEquals('score', null),
          (q) => q.whereBetween('score', 10, 12),
          (q) => q.whereIn('rare', <Object?>['r9', 'r1']),
          (q) => q.whereIn('group', <Object?>['g2', 'g0']),
          (q) => q.whereEquals('group', 'g2').whereGreaterThan('score', 80),
          (q) => q.whereEquals('nested.n', 3),
          (q) => q.whereEquals('group', 'g0').whereEquals('nested.n', 3),
        ];
    final List<QueryBuilder Function(QueryBuilder)> shapes =
        <QueryBuilder Function(QueryBuilder)>[
          (q) => q,
          (q) => q.limit(0),
          (q) => q.limit(5),
          (q) => q.offset(7),
          (q) => q.limit(9).offset(4),
          (q) => q.limit(2000).offset(5000),
          (q) => q.orderBy('score'),
          (q) => q.orderBy('score', descending: true).limit(11).offset(3),
          (q) => q.orderBy('group', nullsLast: true).limit(40),
        ];
    for (int f = 0; f < filters.length; f++) {
      for (int s = 0; s < shapes.length; s++) {
        final String reason = 'filter $f, shape $s';
        QueryBuilder query(ReaxDB db) => shapes[s](filters[f](db.query('d')));
        final List<Map<String, dynamic>> disk = await query(
          databases[0],
        ).find();
        expect(await query(databases[1]).find(), disk, reason: reason);
        final bool sameOrder = s >= 6;
        final List<Map<String, dynamic>> plain = await query(
          databases[2],
        ).find();
        expect(plain, hasLength(disk.length), reason: reason);
        if (sameOrder) expect(plain, disk, reason: reason);
        for (final ReaxDB db in databases) {
          expect(await query(db).count(), disk.length, reason: reason);
        }
        expect(
          await query(databases[1]).findOne(),
          await query(databases[0]).findOne(),
          reason: reason,
        );
      }
    }
  });
}
