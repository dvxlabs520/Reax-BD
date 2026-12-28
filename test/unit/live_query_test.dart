/// `query.watch()`: the results are always what `find()` gives in the end,
/// and nothing runs for changes that cannot matter.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/query/document_store.dart';
import 'package:reaxdb_dart/src/core/query/query_builder.dart';
import 'package:reaxdb_dart/src/core/streams/reactive_stream.dart';
import 'package:test/test.dart';

import '../support/io.dart';
import '../support/temp_dir.dart';

typedef _Docs = List<Map<String, dynamic>>;

/// Waits until [done], however slow the machine is. What is checked next
/// tells what is wrong when that never happens.
Future<void> _until(bool Function() done) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!done() && watch.elapsed.inSeconds < 20) {
    await Future<void>.delayed(const Duration(milliseconds: 1));
  }
}

void main() {
  for (final (String name, bool memory, bool background)
      in <(String, bool, bool)>[
        ('on disk', false, false),
        ('keepInMemory', true, false),
        ('background', false, true),
        ('background, keepInMemory', true, true),
      ]) {
    group(name, () {
      late Directory root;
      late ReaxDB db;

      setUp(() async {
        root = await Directory.systemTemp.createTemp('reaxdb_live_');
        db = await ReaxDB.open(
          path: '${root.path}/db',
          keepInMemory: memory,
          background: background,
        );
      });
      tearDown(() async {
        await ReaxDB.closeAll();
        await deleteTempDirectory(root);
      });

      /// Time for updates that should not come. What should come is waited
      /// for with [_until]: a query that took long rests as long before it
      /// runs again, so there is no telling when that is.
      Future<void> settle() async {
        for (int i = 0; i < 6; i++) {
          await db.get<Object>('settle');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      for (int seed = 1; seed <= 6; seed++) {
        test('random writes, seed $seed', () async {
          final Random random = Random(seed);
          if (seed.isEven) await db.createIndex('d', <String>['a']);
          Object? value() => switch (random.nextInt(6)) {
            0 => null,
            1 => 'x${random.nextInt(3)}',
            _ => random.nextInt(8),
          };
          Map<String, dynamic> document() => <String, dynamic>{
            'a': value(),
            'b': value(),
          };
          QueryBuilder build() {
            final QueryBuilder query = db.query('d');
            for (int i = random.nextInt(3); i > 0; i--) {
              final String field = random.nextBool() ? 'a' : 'b';
              switch (random.nextInt(4)) {
                case 0:
                  query.whereEquals(field, value());
                case 1:
                  query.whereGreaterThan(field, value());
                case 2:
                  query.whereIn(field, <Object?>[value(), value()]);
                default:
                  query.whereNotEquals(field, value());
              }
            }
            if (random.nextBool()) {
              query.orderBy('b', descending: random.nextBool());
            }
            if (random.nextBool()) query.limit(random.nextInt(5));
            if (random.nextBool()) query.offset(random.nextInt(4));
            if (random.nextInt(4) == 0) query.search('x1');
            if (random.nextInt(3) == 0) {
              final Object? one = value();
              final Object? two = value();
              query.whereAny(<void Function(QueryBuilder)>[
                (QueryBuilder q) => q.whereEquals('a', one),
                (QueryBuilder q) => q.whereGreaterThan('b', two),
              ]);
            }
            if (random.nextInt(4) == 0) query.join('other', 'a', 'a');
            return query;
          }

          final List<QueryBuilder> queries = <QueryBuilder>[
            for (int i = 0; i < 12; i++) build(),
          ];
          final List<_Docs?> latest = List<_Docs?>.filled(12, null);
          final List<StreamSubscription<_Docs>> listeners =
              <StreamSubscription<_Docs>>[
                for (int i = 0; i < queries.length; i++)
                  queries[i].watch().listen((_Docs docs) => latest[i] = docs),
              ];
          final List<Future<Object?>> writes = <Future<Object?>>[];
          for (int round = 0; round < 12; round++) {
            for (int i = random.nextInt(8); i >= 0; i--) {
              final String id = '${random.nextInt(12)}';
              final String key =
                  '${random.nextInt(5) == 0 ? 'other' : 'd'}:$id';
              final Future<Object?> write = switch (random.nextInt(6)) {
                0 => db.delete(key),
                1 => db.putBatch(<String, Object?>{
                  for (int j = 0; j < 5; j++) 'd:$j': document(),
                }),
                2 => db.transaction<void>((ReaxTransaction tx) async {
                  await tx.put(key, document());
                  await tx.delete('d:${random.nextInt(12)}');
                }),
                3 => db.query('d').whereEquals('a', 3).update(<String, dynamic>{
                  'b': random.nextInt(8),
                }),
                _ => db.put(key, document()),
              };
              if (random.nextBool()) {
                await write;
              } else {
                writes.add(write);
              }
              if (random.nextInt(3) == 0) {
                await Future<void>.delayed(
                  Duration(microseconds: random.nextInt(1500)),
                );
              }
            }
            if (random.nextInt(3) == 0) {
              final StreamSubscription<_Docs> one =
                  listeners[random.nextInt(listeners.length)];
              one.isPaused ? one.resume() : one.pause();
            }
          }
          for (final StreamSubscription<_Docs> listener in listeners) {
            if (listener.isPaused) listener.resume();
          }
          await Future.wait(writes);
          for (int i = 0; i < queries.length; i++) {
            final String found = jsonEncode(await queries[i].find());
            await _until(() => jsonEncode(latest[i]) == found);
            expect(jsonEncode(latest[i]), found, reason: 'query $i');
          }
          for (final StreamSubscription<_Docs> listener in listeners) {
            await listener.cancel();
          }
        });
      }

      test('changes that cannot matter run nothing', () async {
        await db.putBatch(<String, Object?>{
          'u:1': <String, dynamic>{'age': 20},
          'u:2': <String, dynamic>{'age': 10},
        });
        final List<int> sizes = <int>[];
        final StreamSubscription<_Docs> listener = db
            .query('u')
            .whereGreaterThan('age', 18)
            .watch()
            .listen((_Docs docs) => sizes.add(docs.length));
        await _until(() => sizes.isNotEmpty);
        expect(sizes, <int>[1]);
        await db.put('u:2', <String, dynamic>{'age': 11});
        await db.put('u:3', <String, dynamic>{'age': 12});
        await db.put('u:4', 'not a document');
        await db.put('uu:1', <String, dynamic>{'age': 50});
        await db.delete('u:2');
        await settle();
        expect(sizes, <int>[1]);
        await db.put('u:3', <String, dynamic>{'age': 19});
        await _until(() => sizes.length >= 2);
        expect(sizes, <int>[1, 2]);
        await db.put('u:1', <String, dynamic>{'age': 1});
        await _until(() => sizes.length >= 3);
        expect(sizes, <int>[1, 2, 1]);
        await db.delete('u:3');
        await _until(() => sizes.length >= 4);
        expect(sizes, <int>[1, 2, 1, 0]);
        await listener.cancel();
      });

      test('a batch is one update, and is never seen in part', () async {
        final List<int> sizes = <int>[];
        final StreamSubscription<_Docs> listener = db
            .query('u')
            .watch()
            .listen((_Docs docs) => sizes.add(docs.length));
        await _until(() => sizes.isNotEmpty);
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 500; i++) 'u:$i': <String, dynamic>{'n': i},
        });
        await _until(() => sizes.last == 500);
        expect(sizes.first, 0);
        expect(sizes.last, 500);
        expect(sizes.toSet(), <int>{0, 500});
        expect(sizes.length, lessThanOrEqualTo(3));
        await listener.cancel();
      });

      test('a document leaves when it expires', () async {
        await db.put('u:1', <String, dynamic>{'n': 1});
        final StreamIterator<_Docs> updates = StreamIterator<_Docs>(
          db.query('u').watch(),
        );
        expect(await updates.moveNext(), isTrue);
        expect(updates.current, hasLength(1));
        await db.put('u:2', <String, dynamic>{
          'n': 2,
        }, ttl: const Duration(seconds: 2));
        expect(await updates.moveNext(), isTrue);
        expect(updates.current, hasLength(2));
        // Nothing is written from here on.
        expect(
          await updates.moveNext().timeout(const Duration(seconds: 20)),
          isTrue,
        );
        expect(updates.current, hasLength(1));
        await updates.cancel();
      });

      test('a change to a joined collection is an update', () async {
        await db.put('u:1', <String, dynamic>{'city': 1});
        final StreamIterator<_Docs> updates = StreamIterator<_Docs>(
          db.query('u').join('c', 'city', 'n').watch(),
        );
        await updates.moveNext();
        expect(updates.current.single, isNot(contains('_joined_c')));
        await db.put('c:1', <String, dynamic>{'n': 1});
        await updates.moveNext();
        expect(updates.current.single['_joined_c'], hasLength(1));
        await updates.cancel();
      });

      test('a paused listener gets the latest results only', () async {
        final List<int> seen = <int>[];
        final StreamSubscription<_Docs> listener = db
            .query('u')
            .watch()
            .listen((_Docs docs) => seen.add(docs.length));
        await _until(() => seen.isNotEmpty);
        listener.pause();
        for (int i = 0; i < 20; i++) {
          await db.put('u:$i', <String, dynamic>{'n': i});
        }
        await settle();
        expect(seen, <int>[0]);
        listener.resume();
        await _until(() => seen.length >= 2);
        expect(seen, <int>[0, 20]);
        await listener.cancel();
      });

      test('the query is fixed when watch is called', () async {
        final List<Object?> ages = <Object?>[1];
        final QueryBuilder query = db.query('u').whereIn('age', ages);
        final Stream<_Docs> stream = query.watch();
        ages.add(2);
        query.limit(0);
        await db.put('u:1', <String, dynamic>{'age': 1});
        await db.put('u:2', <String, dynamic>{'age': 2});
        // Every listener has a run of its own.
        expect(await stream.first, hasLength(1));
        expect(await stream.first, hasLength(1));
      });

      test('a list or map compared with is fixed too', () async {
        final List<Object?> tags = <Object?>['a', <String, dynamic>{}];
        final Map<String, dynamic> place = <String, dynamic>{'city': 'x'};
        final Stream<_Docs> byTags = db
            .query('u')
            .whereEquals('tags', tags)
            .watch();
        final Stream<_Docs> byPlace = db
            .query('u')
            .whereEquals('place', place)
            .watch();
        await db.put('u:1', <String, dynamic>{'tags': tags, 'place': place});
        tags.add('b');
        (tags[1]! as Map<String, dynamic>)['c'] = 1;
        place['city'] = 'y';
        expect(await byTags.first, hasLength(1));
        expect(await byPlace.first, hasLength(1));
      });

      test('results may be changed by who gets them', () async {
        await db.put('u:1', <String, dynamic>{'age': 1});
        final StreamIterator<_Docs> updates = StreamIterator<_Docs>(
          db.query('u').watch(),
        );
        await updates.moveNext();
        updates.current.single['age'] = 99;
        updates.current.clear();
        await db.put('u:2', <String, dynamic>{'age': 2});
        await updates.moveNext();
        expect(jsonEncode(updates.current), '[{"age":1},{"age":2}]');
        await updates.cancel();
      });

      test('an error is delivered and the stream goes on', () async {
        final List<Object> got = <Object>[];
        await db.put('u:1', <String, dynamic>{'age': 1});
        final StreamSubscription<_Docs> listener = db
            .query('u')
            .where('age', QueryOperator.between, 'not a pair')
            .watch()
            .listen(got.add, onError: got.add);
        await _until(() => got.isNotEmpty);
        expect(got.single, isA<QueryException>());
        await db.delete('u:1');
        await _until(() => got.length >= 2);
        expect(got.last, isEmpty);
        await listener.cancel();
      });

      test('typed collections, and other isolation of values', () async {
        final ReaxCollection<int> ages = db.collection<int>(
          'u',
          fromJson: (Map<String, dynamic> json) => json['age'] as int,
          toJson: (int age) => <String, dynamic>{'age': age},
        );
        // Another listener that changes the events it gets.
        final StreamSubscription<DatabaseChangeEvent> other = db
            .watchCollection('u')
            .listen((DatabaseChangeEvent event) {
              (event.value! as Map<String, dynamic>)['age'] = 0;
            });
        final List<List<int>> seen = <List<int>>[];
        final StreamSubscription<List<int>> listener = ages
            .watchQuery(
              (QueryBuilder q) => q.whereGreaterThan('age', 18).orderBy('age'),
            )
            .listen(seen.add);
        await _until(() => seen.isNotEmpty);
        await ages.put('a', 30);
        await _until(() => seen.length >= 2);
        await ages.put('b', 20);
        await _until(() => seen.length >= 3);
        expect(seen, <List<int>>[
          <int>[],
          <int>[30],
          <int>[20, 30],
        ]);
        await listener.cancel();
        await other.cancel();
      });

      test('the stream ends when the database closes', () async {
        await db.put('u:1', <String, dynamic>{'age': 1});
        final List<Object> errors = <Object>[];
        int ended = 0;
        for (int i = 0; i < 3; i++) {
          db
              .query('u')
              .watch()
              .listen((_) {}, onError: errors.add, onDone: () => ended++);
        }
        if (background) {
          await settle(); // one with runs done, below ones just started
        }
        final Stream<_Docs> late = db.query('u').watch();
        late.listen((_) {}, onError: errors.add, onDone: () => ended++);
        unawaited(db.put('u:2', <String, dynamic>{'age': 2}));
        await db.close();
        await _until(() => ended >= 4);
        expect(errors, isEmpty);
        expect(ended, 4);
        await expectLater(
          late,
          emitsInOrder(<Object>[
            emitsError(isA<DatabaseClosedException>()),
            emitsDone,
          ]),
        );
      });
    });
  }

  test('a document changed while it is being read is read again', () async {
    final ChangeStreamHub hub = ChangeStreamHub();
    final _SlowStore store = _SlowStore()..value = 0;
    final List<_Docs> seen = <_Docs>[];
    final StreamSubscription<_Docs> listener = QueryBuilder(
      collection: 'u',
      store: store,
      observe: hub.observe,
    ).whereEquals('a', 1).watch().listen(seen.add);
    Future<void> results(int count) async {
      await _until(() => seen.length >= count);
      expect(seen, hasLength(count));
    }

    void write(int value) {
      store.value = value;
      hub.publish(
        DatabaseChangeEvent(
          type: ChangeType.put,
          key: 'u:1',
          value: <String, dynamic>{'a': value},
          timestamp: DateTime.now(),
        ),
      );
    }

    await results(1);
    expect(seen.single, isEmpty);

    // The next run reads the document with a: 1. Before the run ends the
    // document becomes one that does not match, as the last results it is
    // compared with say it did not before either.
    store.gate = Completer<void>();
    store.read = Completer<void>();
    write(1);
    await store.read!.future;
    write(2);
    // Long enough for the query to rest before it runs again.
    await Future<void>.delayed(const Duration(milliseconds: 20));
    store.gate!.complete();
    await results(3);
    expect(seen[1], hasLength(1));
    expect(seen.last, isEmpty);
    await listener.cancel();
    await hub.close();
  });

  test('nothing is left observing after a cancel or a close', () async {
    final ChangeStreamHub hub = ChangeStreamHub();
    int runs = 0;
    Stream<_Docs> watch() => QueryBuilder(
      collection: 'u',
      store: _NoStore(),
      observe: hub.observe,
      runner: (QuerySpec _, QueryTerminal _, Object? _) async {
        runs++;
        throw const QueryException('no results here');
      },
    ).join('o', 'a', 'a').watch();

    expect(hub.isWatched('u:1'), isFalse);
    final StreamSubscription<_Docs> one = watch().listen(null, onError: (_) {});
    final StreamSubscription<_Docs> two = watch().listen(null, onError: (_) {});
    expect(hub.isWatched('u:1'), isTrue);
    expect(hub.isWatched('o:1'), isTrue);
    expect(hub.isWatched('uu:1'), isFalse);
    await Future<void>.delayed(Duration.zero);
    expect(runs, 2);
    await one.cancel();
    expect(hub.isWatched('u:1'), isTrue);
    await two.cancel();
    expect(hub.isWatched('u:1'), isFalse);
    expect(hub.isWatched('o:1'), isFalse);

    // Cancelled before its first run.
    await watch().listen(null).cancel();
    await Future<void>.delayed(Duration.zero);
    expect(runs, 2);

    final Future<void> ended = watch().handleError((_) {}).drain<void>();
    await hub.close();
    await ended;
    expect(hub.isWatched('u:1'), isFalse);
  });
}

class _NoStore implements DocumentStore {
  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

class _SlowStore extends _NoStore {
  int value = 1;
  Completer<void>? gate;

  /// Completed when the document has been read.
  Completer<void>? read;

  @override
  bool get sharesDocuments => false;

  @override
  int? sizeNow(String collection) => null;

  @override
  bool walkDocumentsNow(
    String collection,
    bool Function(Map<String, dynamic> document) visit,
  ) => false;

  @override
  bool visitDocumentsNow(
    String collection,
    bool Function(Map<String, dynamic> document) test,
    bool Function(DocumentRecord record) visit,
  ) => false;

  @override
  Stream<List<DocumentRecord>> scanDocuments(String collection) async* {
    yield <DocumentRecord>[
      DocumentRecord('1', <String, dynamic>{'a': value}),
    ];
    if (read case final Completer<void> read? when !read.isCompleted) {
      read.complete();
    }
    await gate?.future;
  }
}
