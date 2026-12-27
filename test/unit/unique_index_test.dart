/// Unique indexes and `whereAny`: the cases worth writing out.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';
import '../support/temp_dir.dart';

void main() {
  for (final (String name, bool memory, bool background)
      in <(String, bool, bool)>[
        ('on disk', false, false),
        ('keepInMemory', true, false),
        ('background', false, true),
      ]) {
    group('unique indexes, $name', () {
      late Directory root;
      late ReaxDB db;

      Future<ReaxDB> open() => ReaxDB.open(
        path: '${root.path}/db',
        keepInMemory: memory,
        background: background,
      );

      setUp(() async {
        root = await Directory.systemTemp.createTemp('reaxdb_unique_');
        db = await open();
      });
      tearDown(() async {
        await ReaxDB.closeAll();
        await deleteTempDirectory(root);
      });

      Map<String, dynamic> user(Object? email, [int age = 1]) =>
          <String, dynamic>{'email': email, 'age': age};

      final Matcher refused = throwsA(
        isA<UniqueConstraintException>()
            .having((UniqueConstraintException e) => e.id, 'id', 'b')
            .having((UniqueConstraintException e) => e.existingId, 'has', 'a')
            .having(
              (UniqueConstraintException e) => e.fields,
              'fields',
              <String>['email'],
            ),
      );

      test('a second document with the same value is refused', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        expect(db.listIndexes().single.unique, isTrue);
        await db.put('u:a', user('x'));
        await expectLater(db.put('u:b', user('x')), refused);
        expect(await db.exists('u:b'), isFalse);
        await expectLater(
          db.transaction((ReaxTransaction tx) async {
            await tx.put('other', 1);
            await tx.put('u:b', user('x'));
          }),
          refused,
        );
        expect(await db.exists('other'), isFalse);
        await expectLater(
          db.compareAndSwap<Object>('u:b', null, user('x')),
          refused,
        );
        // Its own value again, another value, no value.
        await db.put('u:a', user('x', 2));
        await db.put('u:b', user('X'));
        await db.put('u:c', user(null));
        await db.put('u:d', user(null));
        await db.put('v:b', user('x'));
        // Once free, it can be taken.
        await db.delete('u:a');
        await db.put('u:b', user('x'));
        expect(await db.query('u').whereEquals('email', 'x').count(), 1);
      });

      test('integers beyond 2^53 are compared exactly', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        final int big = int.parse('9007199254740992');
        await db.put('u:a', user(big));
        await db.put('u:c', user(big + 1)); // the same double
        await expectLater(db.put('u:b', user(big)), refused);
        await expectLater(
          db.put('u:b', user(big + 1)),
          throwsA(isA<UniqueConstraintException>()),
        );
        await db.put('u:b', user(big + 2));
      }, testOn: 'vm');

      test('a value is free once its document has expired', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        await db.put('u:a', user('x'), ttl: const Duration(milliseconds: 300));
        await expectLater(db.put('u:b', user('x')), refused);
        await Future<void>.delayed(const Duration(milliseconds: 350));
        await db.put('u:b', user('x'));
        // The first one was never read or purged. Writing it again as it was
        // does not get it its value back.
        await expectLater(
          db.put('u:a', user('x')),
          throwsA(isA<UniqueConstraintException>()),
        );
        await db.purgeExpired();
        expect(await db.query('u').whereEquals('email', 'x').count(), 1);
        await expectLater(
          db.put('u:c', user('x')),
          throwsA(isA<UniqueConstraintException>()),
        );
      });

      test('creating one over equal documents fails and leaves none', () async {
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 1300; i++) 'u:$i': user('e$i'),
          'u:zz': user('e3'),
        });
        await expectLater(
          db.createIndex('u', <String>['email'], unique: true),
          throwsA(isA<UniqueConstraintException>()),
        );
        expect(db.listIndexes(), isEmpty);
        await db.put('u:yy', user('e4'));
        await db.deleteBatch(<String>['u:zz', 'u:yy']);
        await db.createIndex('u', <String>['email'], unique: true);
        expect(await db.query('u').whereEquals('email', 'e3').count(), 1);
      });

      test('writes made while it is being created cannot slip in', () async {
        for (int round = 0; round < 8; round++) {
          await db.putBatch(<String, Object?>{
            for (int i = 0; i < 1100; i++) 'u:$i': user('e$i'),
          });
          bool created = false;
          final Future<void> creating = db
              .createIndex('u', <String>['email'], unique: true)
              .then<void>(
                (_) => created = true,
                onError: (Object e) {
                  if (e is! UniqueConstraintException) throw e;
                },
              );
          for (int i = 0; i < round; i++) {
            await db.get<Object>('u:1');
          }
          bool written = true;
          try {
            await db.put('u:new', user('e${round.isEven ? 1099 : 0}'));
          } on UniqueConstraintException {
            written = false;
          }
          await creating;
          expect(created && written, isFalse, reason: 'round $round');
          expect(created || written, isTrue, reason: 'round $round');
          if (created) await db.dropIndex('u', <String>['email']);
          await db.delete('u:new');
        }
      });

      test('documents that expired with the value are deleted', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        for (int i = 0; i < 30; i++) {
          await db.put('u:$i', user('x'), ttl: const Duration(milliseconds: 1));
          await Future<void>.delayed(const Duration(milliseconds: 3));
        }
        // Each check would have had to load all of them otherwise.
        expect(await db.purgeExpired(), lessThan(5));
      });

      test('equal documents among many are found wherever they are', () async {
        for (final (int, int) pair in <(int, int)>[
          (0, 1),
          (7, 2900),
          (2998, 2999),
        ]) {
          await db.putBatch(<String, Object?>{
            for (int i = 0; i < 3000; i++)
              'u:$i': user(i == pair.$2 ? pair.$1 : i),
            // None of these takes a value.
            for (int i = 0; i < 1200; i++) 'u:n$i': user(null),
          });
          await db.putBatch(<String, Object?>{
            for (int i = 0; i < 1200; i++) 'u:e$i': user(5),
          }, ttl: const Duration(milliseconds: 1));
          await Future<void>.delayed(const Duration(milliseconds: 5));
          await expectLater(
            db.createIndex('u', <String>['email'], unique: true),
            throwsA(
              isA<UniqueConstraintException>().having(
                (UniqueConstraintException e) => <String>{e.id, e.existingId},
                'documents',
                <String>{'${pair.$1}', '${pair.$2}'},
              ),
            ),
          );
          expect(db.listIndexes(), isEmpty);
        }
        await db.delete('u:2999');
        await db.createIndex('u', <String>['email'], unique: true);
      });

      test('equal documents far apart are found', () async {
        await db.put('u:a', user('x'));
        await db.put('u:z', user('x'));
        // All of these come between the two, and do not count.
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 1200; i++) 'u:m$i': user('x'),
        }, ttl: const Duration(milliseconds: 1));
        await Future<void>.delayed(const Duration(milliseconds: 5));
        await expectLater(
          db.createIndex('u', <String>['email'], unique: true),
          throwsA(isA<UniqueConstraintException>()),
        );
        await db.delete('u:z');
        await db.createIndex('u', <String>['email'], unique: true);
      });

      test('a backup never has one that is not complete', () async {
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 4000; i++) 'u:$i': user(i == 3999 ? 0 : i),
        });
        final Future<Object?> creating = db
            .createIndex('u', <String>['email'], unique: true)
            .then<Object?>((_) => null, onError: (Object error) => error);
        final Uint8List archive = await db.exportToBytes();
        expect(await creating, isA<UniqueConstraintException>());
        final ReaxDB copy = await ReaxDB.importFromBytes(
          archive,
          path: '${root.path}/copy',
        );
        expect(copy.listIndexes(), isEmpty);
        await copy.put('u:0', user(0, 2));
      });

      test('it survives reopening, a backup and a rekey', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        await db.createIndex('u', <String>['age']);
        await db.put('u:a', user('x'));
        final Uint8List archive = await db.exportToBytes();
        Future<void> check(ReaxDB database) async {
          expect(
            <String, bool>{
              for (final IndexDefinition d in database.listIndexes())
                d.name: d.unique,
            },
            <String, bool>{'u.email': true, 'u.age': false},
          );
          await expectLater(database.put('u:b', user('x')), refused);
        }

        await db.close();
        db = await open();
        await check(db);
        db = await db.rekey(
          EncryptionConfig.aes256(
            key: Uint8List.fromList(List<int>.filled(32, 1)),
          ),
        );
        await check(db);
        await db.close();
        await check(
          await ReaxDB.importFromBytes(archive, path: '${root.path}/copy'),
        );
      });

      test('importEntries reports what was refused', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        final ImportReport report = await db.importEntries(
          Stream<MapEntry<String, Object?>>.fromIterable(
            <MapEntry<String, Object?>>[
              MapEntry<String, Object?>('u:1', user('x')),
              MapEntry<String, Object?>('u:2', user('y')),
              MapEntry<String, Object?>('u:3', user('x')),
              MapEntry<String, Object?>('u:4', user('z')),
            ],
          ),
        );
        expect(report.imported, 3);
        expect(report.failures.single.key, 'u:3');
        expect(report.failures.single.error, isA<UniqueConstraintException>());
      });

      test('writes at the same time: one of them wins', () async {
        await db.createIndex('u', <String>['email'], unique: true);
        final List<bool> stored = await Future.wait(<Future<bool>>[
          for (int i = 0; i < 20; i++)
            db
                .put('u:$i', user('x'))
                .then(
                  (_) => true,
                  onError: (Object e) {
                    expect(e, isA<UniqueConstraintException>());
                    return false;
                  },
                ),
        ]);
        expect(stored.where((bool s) => s), hasLength(1));
        expect(await db.query('u').count(), 1);
      });
    });
  }

  group('whereAny', () {
    late Directory root;
    late ReaxDB db;

    setUp(() async {
      root = await Directory.systemTemp.createTemp('reaxdb_any_');
      db = await ReaxDB.open(path: '${root.path}/db');
      await db.putBatch(<String, Object?>{
        'u:1': <String, dynamic>{'n': 1, 'city': 'Lima', 'age': 20},
        'u:2': <String, dynamic>{'n': 2, 'city': 'Lima', 'age': 70},
        'u:3': <String, dynamic>{'n': 3, 'city': 'Cusco', 'age': 70},
        'u:4': <String, dynamic>{'n': 4, 'city': 'Cusco', 'age': 30},
      });
    });
    tearDown(() async {
      await ReaxDB.closeAll();
      await deleteTempDirectory(root);
    });

    Future<List<Object?>> found(QueryBuilder query) async => <Object?>[
      for (final Map<String, dynamic> d in await query.orderBy('n').find())
        d['n'],
    ];

    test('a document must match one of the alternatives', () async {
      QueryBuilder query() =>
          db.query('u').whereAny(<void Function(QueryBuilder)>[
            (QueryBuilder q) => q.whereEquals('city', 'Lima'),
            (QueryBuilder q) => q.whereGreaterThan('age', 60),
          ]);
      for (final List<String>? index in <List<String>?>[
        null,
        <String>['city'],
        <String>['age'],
      ]) {
        if (index != null) await db.createIndex('u', index);
        expect(await found(query()), <int>[1, 2, 3]);
        expect(await query().count(), 3);
        expect(await found(query().whereLessThan('age', 60)), <int>[1]);
      }
    });

    test('empty lists and empty alternatives', () async {
      expect(
        await found(db.query('u').whereAny(<void Function(QueryBuilder)>[])),
        isEmpty,
      );
      expect(
        await db.query('u').whereAny(<void Function(QueryBuilder)>[]).count(),
        0,
      );
      expect(
        await found(
          db.query('u').whereAny(<void Function(QueryBuilder)>[
            (QueryBuilder q) => q.whereEquals('n', 1),
            (QueryBuilder q) {},
          ]),
        ),
        <int>[1, 2, 3, 4],
      );
    });

    test('an alternative can only have conditions', () {
      for (final void Function(QueryBuilder) wrong
          in <void Function(QueryBuilder)>[
            (QueryBuilder q) => q.limit(1),
            (QueryBuilder q) => q.offset(1),
            (QueryBuilder q) => q.orderBy('n'),
            (QueryBuilder q) => q.search('x'),
            (QueryBuilder q) => q.join('v', 'a', 'a'),
            (QueryBuilder q) => q.aggregate((AggregationBuilder a) {}),
          ]) {
        expect(
          () => db.query('u').whereAny(<void Function(QueryBuilder)>[wrong]),
          throwsA(isA<QueryException>()),
        );
      }
    });

    test('a document that changes alternative is always found', () async {
      await db.createIndex('u', <String>['city']);
      await db.createIndex('u', <String>['age']);
      await db.put('u:9', <String, dynamic>{'n': 9, 'city': 'Lima'});
      bool done = false;
      final Future<void> writer = () async {
        for (int i = 0; !done; i++) {
          await db.put('u:9', <String, dynamic>{
            'n': 9,
            'city': i.isEven ? 'Lima' : 'none',
            'age': i.isEven ? 0 : 70,
          });
        }
      }();
      for (int i = 0; i < 150; i++) {
        final List<Object?> ids = await found(
          db.query('u').whereAny(<void Function(QueryBuilder)>[
            (QueryBuilder q) => q.whereEquals('city', 'Lima'),
            (QueryBuilder q) => q.whereGreaterThan('age', 60),
          ]),
        );
        expect(ids, contains(9), reason: 'read $i');
      }
      done = true;
      await writer;
    });
  });
}
