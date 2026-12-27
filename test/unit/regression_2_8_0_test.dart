/// Regression tests for the defects fixed in 2.8.0.
///
/// Every test reproduces a failure found by the 2.7.0 audit through the
/// public API; it fails on 2.7.0, in some cases only with `background: true`
/// (test/background_suite_test.dart), and passes now.
/// `engine_regression_2_8_0_test.dart` covers the storage engine.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/legacy/legacy_encryption.dart';
import 'package:test/test.dart';

import '../support/io.dart';

typedef _Json = Map<String, dynamic>;

class _Address {
  _Address(this.city);

  final String city;

  _Json toJson() => <String, dynamic>{'city': city};
}

EncryptionConfig _key(int seed) => EncryptionConfig.aes256(
  key: Uint8List.fromList(List<int>.generate(32, (int i) => i + seed)),
);

Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 50));

void main() {
  late Directory root;
  int counter = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_271_');
  });

  tearDown(() async {
    await ReaxDB.closeAll();
    await root.delete(recursive: true);
  });

  String at(String name) => p.join(root.path, name);

  Future<ReaxDB> openAt(
    String path, {
    bool memory = false,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    LegacyMigrationMode legacy = LegacyMigrationMode.detect,
  }) => ReaxDB.open(
    path: path,
    keepInMemory: memory,
    encryption: encryption,
    syncMode: SyncMode.none,
    legacyMigration: legacy,
    logOutputs: <LogOutput>[],
  );

  for (final bool memory in <bool>[false, true]) {
    Future<ReaxDB> open() => openAt(at('db${counter++}'), memory: memory);

    group(memory ? 'keepInMemory' : 'on disk', () {
      test('a Map<dynamic, dynamic> document is indexed', () async {
        final ReaxDB db = await open();
        await db.put('a:1', <dynamic, dynamic>{'city': 'X'});
        await db.createIndex('a', <String>['city']);
        await db.put('a:2', <dynamic, dynamic>{'city': 'X'});
        await db.put('a:1', <dynamic, dynamic>{'city': 'X', 'z': 1});
        expect(await db.query('a').whereEquals('city', 'X').count(), 2);
        await db.put('a:1', <dynamic, dynamic>{'city': 'Y'});
        expect(await db.query('a').whereEquals('city', 'X').count(), 1);
      });

      test('a nested object with toJson is indexed and published', () async {
        final ReaxDB db = await open();
        await db.createIndex('a', <String>['address.city']);
        final List<Object?> seen = <Object?>[];
        final StreamSubscription<DatabaseChangeEvent> subscription = db
            .watchCollection('a')
            .listen((DatabaseChangeEvent e) => seen.add(e.value));
        await _settle();
        await db.put('a:1', <String, dynamic>{'address': _Address('X')});
        await _settle();
        expect(
          await db.query('a').whereEquals('address.city', 'X').find(),
          hasLength(1),
        );
        expect(seen, <Object>[
          <String, dynamic>{
            'address': <String, dynamic>{'city': 'X'},
          },
        ]);
        await subscription.cancel();
      });

      test('a map changed after put does not change its index', () async {
        final ReaxDB db = await open();
        await db.createIndex('a', <String>['n']);
        final _Json shared = <String, dynamic>{};
        final List<Future<void>> writes = <Future<void>>[];
        for (int i = 0; i < 10; i++) {
          shared['n'] = i;
          writes.add(db.put('a:$i', shared));
        }
        await Future.wait(writes);
        expect((await db.get<_Json>('a:3'))!['n'], 3);
        expect(await db.query('a').whereEquals('n', 3).find(), hasLength(1));
      });

      test('queries are complete while an index is being built', () async {
        final ReaxDB db = await open();
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 3000; i++) 'a:$i': <String, dynamic>{'g': i % 5},
        });
        bool done = false;
        final Future<void> build = db
            .createIndex('a', <String>['g'])
            .whenComplete(() => done = true);
        final Set<int> counts = <int>{};
        while (!done) {
          counts.add(await db.query('a').whereEquals('g', 1).count());
          await Future<void>.delayed(Duration.zero);
        }
        await build;
        counts.add(await db.query('a').whereEquals('g', 1).count());
        expect(counts, <int>{600});
      });

      test('dropping an index while creating it leaves it usable', () async {
        final ReaxDB db = await open();
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 5000; i++) 'a:$i': <String, dynamic>{'g': i % 5},
        });
        await db.createIndex('a', <String>['g']);
        await Future.wait(<Future<void>>[
          db.dropIndex('a', <String>['g']),
          db.createIndex('a', <String>['g']),
        ]);
        expect(await db.query('a').whereEquals('g', 1).count(), 1000);
        await db.dropIndex('a', <String>['g']);

        final Future<Object?> build = db
            .createIndex('a', <String>['g'])
            .then<Object?>((_) => null, onError: (Object e) => e);
        await Future<void>.delayed(const Duration(milliseconds: 5));
        try {
          await db.dropIndex('a', <String>['g']);
        } on ReaxDbException {
          // Not registered yet, or already dropped.
        }
        final Object? error = await build;
        expect(error, anyOf(isNull, isA<QueryException>()));
        expect(await db.query('a').whereEquals('g', 1).count(), 1000);
      });

      test('query.update keeps the expiry', () async {
        final ReaxDB db = await open();
        await db.put('a:1', <String, dynamic>{
          'v': 1,
        }, ttl: const Duration(seconds: 2));
        await db.put('a:2', <String, dynamic>{'v': 1});
        await db.query('a').whereEquals('v', 1).update(<String, dynamic>{
          'v': 2,
        });
        expect((await db.get<_Json>('a:1'))!['v'], 2);
        await Future<void>.delayed(const Duration(milliseconds: 2200));
        expect(await db.get<_Json>('a:1'), isNull);
        expect((await db.get<_Json>('a:2'))!['v'], 2);
      });

      test('text survives exactly: byte order marks, half emojis', () async {
        final ReaxDB db = await open();
        await db.put('\uFEFFk', '\uFEFFv');
        await db.put('k', 'v');
        await db.put('half', '\uD83D');
        await db.put('whole', '\u{1F600}');
        expect(await db.get<String>('\uFEFFk'), '\uFEFFv');
        expect(await db.get<String>('half'), '\uD83D');
        expect(await db.get<String>('whole'), '\u{1F600}');
        expect(await db.keys().toList(), <String>[
          'half',
          'k',
          'whole',
          '\uFEFFk',
        ]);
        await exportArchive(db, at('bom.rxdb'));
        final ReaxDB copy = await importArchive(
          archivePath: at('bom.rxdb'),
          path: at('bom_copy$memory'),
        );
        expect(await copy.get<String>('k'), 'v');
        expect(await copy.get<String>('\uFEFFk'), '\uFEFFv');
      });

      test('values come back with the type asked for', () async {
        final ReaxDB db = await open();
        await db.put('small', <int>[1, 2]);
        await db.put('large', <int>[1, 2000]);
        expect(await db.get<List<int>>('small'), <int>[1, 2]);
        expect(await db.get<List<int>>('large'), <int>[1, 2000]);
        await db.put('n:1', null);
        await expectLater(
          db.scan<int>(startKey: 'n:', endKey: 'n;').toList(),
          throwsA(isA<SerializationException>()),
        );
        expect(
          (await db.scan<int?>(startKey: 'n:', endKey: 'n;').toList())
              .single
              .value,
          isNull,
        );
      });

      test('compareAndSwap accepts typed literals', () async {
        final ReaxDB db = await open();
        await db.put('k', <String, dynamic>{'v': 1});
        expect(
          await db.compareAndSwap(
            'k',
            <String, int>{'v': 1},
            <String, int>{'v': 2},
          ),
          isTrue,
        );
        expect(await db.get<_Json>('k'), <String, dynamic>{'v': 2});
      });

      test('integers beyond 2^53 are compared exactly', () async {
        final ReaxDB db = await open();
        final int id = int.parse('1234567890123456789');
        await db.put('o:1', <String, dynamic>{'uid': id});
        await db.put('u:1', <String, dynamic>{'id': id, 'name': 'right'});
        await db.put('u:2', <String, dynamic>{'id': id + 1, 'name': 'wrong'});
        final _Json joined =
            (await db.query('o').join('u', 'uid', 'id').find()).single;
        expect(
          <Object?>[
            for (final dynamic d in joined['_joined_u'] as List<dynamic>)
              (d as _Json)['name'],
          ],
          <String>['right'],
        );

        await db.put('n:1', <String, dynamic>{
          'v': int.parse('9007199254740993'),
        });
        await db.createIndex('n', <String>['v']);
        expect(
          await db.query('n').whereGreaterThan('v', 9007199254740992.0).find(),
          hasLength(1),
        );
      }, testOn: 'vm');

      test('sum and avg do not wrap around', () async {
        final ReaxDB db = await open();
        const int micros = 1790000000000000;
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 6000; i++) 'a:$i': <String, dynamic>{'t': micros},
        });
        final dynamic result = await db
            .query('a')
            .aggregate((AggregationBuilder b) => b.avg('t').sum('t'))
            .executeAggregation();
        expect(result['avg_t'].value, closeTo(micros, 1e6));
        expect(result['sum_t'].value, closeTo(micros * 6000.0, 1e13));
      });

      test('orderBy breaks ties by id, and any limit is accepted', () async {
        final ReaxDB db = await open();
        final List<String> ids = <String>[for (int i = 10; i < 60; i++) '$i'];
        for (final String id in ids.reversed) {
          await db.put('a:$id', <String, dynamic>{'id': id, 'v': 1});
        }
        final List<Object?> paged = <Object?>[];
        for (int offset = 0; offset < 50; offset += 7) {
          paged.addAll(<Object?>[
            for (final _Json d
                in await db
                    .query('a')
                    .orderBy('v')
                    .offset(offset)
                    .limit(7)
                    .find())
              d['id'],
          ]);
        }
        expect(paged, ids);
        final int max = int.parse('9223372036854775807');
        expect(
          await db.query('a').orderBy('v').offset(1).limit(max).find(),
          hasLength(49),
        );
        expect(await db.query('a').offset(1).limit(max).find(), hasLength(49));
      });

      test('a document with an empty id is indexed', () async {
        final ReaxDB db = await open();
        await db.createIndex('a', <String>['v']);
        await db.put('a:', <String, dynamic>{'v': 1});
        expect(await db.query('a').whereEquals('v', 1).find(), hasLength(1));
      });

      test(
        'watch: literal keys, line breaks, events queued at close',
        () async {
          final ReaxDB db = await open();
          final List<String> key = <String>[];
          final List<String> glob = <String>[];
          final List<String> late = <String>[];
          db.watchKey('k*').listen((DatabaseChangeEvent e) => key.add(e.key));
          db.watch('a*z').listen((DatabaseChangeEvent e) => glob.add(e.key));
          final StreamSubscription<DatabaseChangeEvent> paused = db
              .watchPrefix('p*')
              .listen((DatabaseChangeEvent e) => late.add(e.key));
          await _settle();
          paused.pause();
          await db.put('k*', 1);
          await db.put('kother', 1);
          await db.put('a\nz', 1);
          await db.put('p*1', 1);
          await db.put('p1', 1);
          await _settle();
          await db.close();
          paused.resume();
          await _settle();
          expect(key, <String>['k*']);
          expect(glob, <String>['a\nz']);
          expect(late, <String>['p*1']);
        },
      );

      test('importEntries skips a key repeated in one batch', () async {
        final ReaxDB db = await open();
        final ImportReport report = await db.importEntries(
          Stream<MapEntry<String, Object?>>.fromIterable(
            const <MapEntry<String, Object?>>[
              MapEntry<String, Object?>('k', 'first'),
              MapEntry<String, Object?>('k', 'second'),
            ],
          ),
          skipExisting: true,
        );
        expect(report.skipped, 1);
        expect(await db.get<String>('k'), 'first');
      });

      test('whereIn finds a document that moves between its values', () async {
        final ReaxDB db = await open();
        await db.createIndex('a', <String>['state']);
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 2000; i++)
            'a:$i': <String, dynamic>{'state': 'done'},
        });
        for (int round = 0; round < 5; round++) {
          await db.put('a:x', <String, dynamic>{'state': 'open'});
          final Future<List<_Json>> found = db.query('a').whereIn(
            'state',
            <String>['done', 'open'],
          ).find();
          await db.put('a:x', <String, dynamic>{'state': 'done'});
          expect(await found, hasLength(2001));
        }
      });

      test('a key with half of a surrogate pair is refused', () async {
        final ReaxDB db = await open();
        final String cut = 'k\u{1F600}'.substring(0, 2);
        final Matcher refused = throwsA(isA<InvalidKeyException>());
        await expectLater(() => db.put(cut, 1), refused);
        await expectLater(
          () => db.putBatch(<String, Object?>{cut: 1}),
          refused,
        );
        await expectLater(() => db.compareAndSwap<int>(cut, null, 1), refused);
        await expectLater(
          () => db.transaction((ReaxTransaction tx) => tx.put(cut, 1)),
          refused,
        );
        expect(await db.get<int>(cut), isNull);
        await db.delete(cut);
        await db.put('k\u{1F600}', 1);
        expect(await db.get<int>('k\u{1F600}'), 1);
      });

      test('an invalid key fails the transaction, awaited or not', () async {
        final ReaxDB db = await open();
        final String cut = 'k\u{1F600}'.substring(0, 2);
        for (final String bad in <String>['', cut]) {
          await expectLater(
            db.transaction((ReaxTransaction tx) async {
              await tx.put('a', 1);
              unawaited(tx.put(bad, 1));
            }),
            throwsA(isA<InvalidKeyException>()),
          );
          expect(await db.get<int>('a'), isNull);
        }
      });
    });
  }

  test('SimpleReaxDB.query: ? is one character and mixes with *', () async {
    final SimpleReaxDB db = await ReaxDB.simple('simple', path: at('simple'));
    await db.putAll(<String, Object?>{'a1b': 1, 'a12b': 1, 'a1bc': 1});
    expect(await db.query('a?b'), <String>['a1b']);
    expect(await db.query('a?b*'), <String>['a1b', 'a1bc']);
    await db.close();
  });

  group('restore and rekey', () {
    test('keep files of the app that are in the directory', () async {
      final String path = at('mine');
      ReaxDB db = await openAt(path);
      await db.put('k', 1);
      File(p.join(path, 'notes.txt')).writeAsStringSync('keep me');
      Directory(p.join(path, 'photos')).createSync();
      File(p.join(path, 'photos', 'a.jpg')).writeAsStringSync('jpg');
      db = await db.rekey(_key(1));
      expect(await db.get<int>('k'), 1);
      expect(File(p.join(path, 'notes.txt')).readAsStringSync(), 'keep me');
      expect(File(p.join(path, 'photos', 'a.jpg')).existsSync(), isTrue);
      expect(await namesIn(root), hasLength(1));
    }, testOn: 'vm');

    test('an interrupted swap survives a file created meanwhile', () async {
      final String path = at('swap');
      final ReaxDB db = await openAt(path);
      await db.put('k', 'only copy');
      await db.close();
      Directory(path).renameSync('$path.replaced-1766000000000000');
      Directory(path).createSync();
      File(p.join(path, 'other.txt')).writeAsStringSync('new');
      final ReaxDB again = await openAt(path);
      expect(await again.get<String>('k'), 'only copy');
      expect(File(p.join(path, 'other.txt')).readAsStringSync(), 'new');
    }, testOn: 'vm');

    test('old temporary copies are removed, recent ones are not', () async {
      final String path = at('temp');
      await (await openAt(path)).close();
      int micros(Duration age) =>
          DateTime.now().subtract(age).microsecondsSinceEpoch;
      final int old = micros(const Duration(days: 3));
      final int recent = micros(const Duration(minutes: 1));
      for (final int t in <int>[old, recent, 2]) {
        Directory('$path.importing-$t').createSync();
        File('$path.rekey-$t.rxdb').createSync();
      }
      await openAt(path);
      final Set<String> left = <String>{
        for (final FileSystemEntity e in root.listSync()) p.basename(e.path),
      };
      expect(left, <String>{
        'temp',
        'temp.importing-$recent',
        'temp.rekey-$recent.rxdb',
        'temp.importing-2',
        'temp.rekey-2.rxdb',
      });
    }, testOn: 'vm');

    test('importFrom accepts a path that ends in a separator', () async {
      final ReaxDB db = await openAt(at('src'));
      await db.put('k', 1);
      await exportArchive(db, at('b.rxdb'));
      final ReaxDB copy = await importArchive(
        archivePath: at('b.rxdb'),
        path: '${at('copy')}${p.separator}',
      );
      expect(await copy.get<int>('k'), 1);
    });

    test('rekey through a link leaves no old copy behind it', () async {
      final String real = at('real');
      ReaxDB db = await openAt(real);
      await db.put('k', 'secret');
      await db.close();
      Link(at('link')).createSync(real);
      db = await openAt(at('link'));
      db = await db.rekey(_key(1));
      await db.close();
      expect(FileSystemEntity.isLinkSync(at('link')), isTrue);
      db = await openAt(real, encryption: _key(1));
      expect(await db.get<String>('k'), 'secret');
    }, testOn: 'vm && !windows');

    test('close during rekey waits for it', () async {
      final String path = at('busy');
      final ReaxDB db = await openAt(path);
      await db.putBatch(<String, Object?>{
        for (int i = 0; i < 2000; i++) 'k$i': i,
      });
      final Future<ReaxDB> rekeyed = db.rekey(_key(1));
      await db.close();
      final ReaxDB next = await rekeyed;
      expect(await next.get<int>('k7'), 7);
      await next.close();
      expect(await namesIn(root), hasLength(1));
    });

    test('a key was given: plain archives are refused', () async {
      final ReaxDB db = await openAt(at('evil'));
      await db.put('admin', true);
      await exportArchive(db, at('plain.rxdb'));
      await expectLater(
        importArchive(
          archivePath: at('plain.rxdb'),
          path: at('target'),
          archiveEncryption: _key(1),
        ),
        throwsA(isA<EncryptionException>()),
      );
      expect(await somethingAt(at('target')), isFalse);
    });

    test('an archive with a missing record is refused', () async {
      final ReaxDB db = await openAt(at('ten'));
      await db.putBatch(<String, Object?>{
        for (int i = 0; i < 10; i++) 'k$i': i,
      });
      await exportArchive(db, at('ten.rxdb'), encryption: _key(1));
      final Uint8List bytes = await readArchive(at('ten.rxdb'));
      int at0 = 8; // magic, version, flags, kdf
      int varint() {
        int value = 0;
        int shift = 0;
        while (true) {
          final int byte = bytes[at0++];
          value |= (byte & 0x7f) << shift;
          if (byte < 0x80) return value;
          shift += 7;
        }
      }

      for (int i = 0; i < 2; i++) {
        final int length = varint(); // key check, metadata
        at0 += length;
      }
      final int start = at0;
      final int length = varint();
      final List<int> cut = <int>[
        ...bytes.sublist(0, start),
        ...bytes.sublist(at0 + length, bytes.length - 32),
      ];
      File(
        at('cut.rxdb'),
      ).writeAsBytesSync(<int>[...cut, ...sha256.convert(cut).bytes]);
      await expectLater(
        importArchive(
          archivePath: at('cut.rxdb'),
          path: at('target'),
          archiveEncryption: _key(1),
        ),
        throwsA(isA<CorruptionException>()),
      );
    }, testOn: 'vm');
  });

  test(
    '1.x files are ignored, and kept, with LegacyMigrationMode.off',
    () async {
      final String path = at('legacy');
      final Map<String, List<int>> files = <String, List<int>>{
        p.join('wal', 'wal_0001700000000000.wal'): <int>[
          1,
          2,
          3,
          4,
          5,
          6,
          7,
          8,
        ],
        p.join('wal', 'wal_0001700000000001.wal'): <int>[],
        p.join('lsm', 'level_0_1700000000000.sst'): <int>[9, 9, 9, 9],
      };
      files.forEach((String name, List<int> bytes) {
        File(p.join(path, name))
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);
      });
      const LegacyMigrationMode off = LegacyMigrationMode.off;
      ReaxDB db = await openAt(path, legacy: off);
      await db.put('k', 1);
      await db.close();
      db = await openAt(path, legacy: off);
      expect(await db.get<int>('k'), 1);
      db = await db.rekey(_key(1));
      expect(await db.get<int>('k'), 1);
      files.forEach((String name, List<int> bytes) {
        expect(File(p.join(path, name)).readAsBytesSync(), bytes);
      });
    },
    testOn: 'vm',
  );

  test('a wrong 1.x xor key is refused instead of migrating garbage', () async {
    final String path = at('xor');
    Uint8List u32(int v) =>
        (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List();
    Uint8List u64(int v) =>
        (ByteData(8)..setUint64(0, v, Endian.little)).buffer.asUint8List();
    final Uint8List mask = LegacyDecryptor.expandXorKey('mysecret-A');
    final BytesBuilder log = BytesBuilder();
    for (int i = 0; i < 100; i++) {
      final List<int> json = utf8.encode('{"name":"user $i"}');
      final List<int> value = i < 10
          ? <int>[1, ...u64(i)]
          : <int>[0xFF, ...u32(json.length), ...json];
      for (int j = 0; j < value.length; j++) {
        value[j] ^= mask[j % mask.length];
      }
      final List<int> key = utf8.encode('k:$i');
      final List<int> payload = <int>[
        0,
        ...u64(i + 1),
        ...u64(1700000000000),
        ...u32(key.length),
        ...key,
        ...u32(value.length),
        ...value,
      ];
      log
        ..add(u32(payload.length))
        ..add(payload);
    }
    File(p.join(path, 'wal', 'wal_0001700000000000.wal'))
      ..createSync(recursive: true)
      ..writeAsBytesSync(log.takeBytes());

    Future<ReaxDB> migrate(String key) => ReaxDB.open(
      path: path,
      legacyMigration: LegacyMigrationMode.automatic,
      legacyEncryptionKey: key,
      logOutputs: <LogOutput>[],
    );
    await expectLater(
      migrate('mySecret-A'),
      throwsA(isA<EncryptionException>()),
    );
    final ReaxDB db = await migrate('mysecret-A');
    expect(await db.keys().length, 100);
    expect(await db.get<int>('k:3'), 3);
  }, testOn: 'vm');

  group('logging', () {
    test('a file output gets every record, also after a rekey', () async {
      final ReaxLogger logger = ReaxLogger(
        level: LogLevel.info,
        outputs: <LogOutput>[FileLogOutput(at('plain.txt'))],
      );
      final List<Future<void>> writes = <Future<void>>[
        for (int i = 0; i < 50; i++) logger.info('line $i'),
      ];
      await logger.close(); // waits for them
      await Future.wait(writes);
      expect(File(at('plain.txt')).readAsLinesSync(), hasLength(50));

      ReaxDB db = await ReaxDB.open(
        path: at('logged'),
        logLevel: LogLevel.info,
        logOutputs: <LogOutput>[FileLogOutput(at('db.txt'))],
      );
      await db.put('k', 1);
      db = await db.rekey(_key(1));
      await exportArchive(db, at('after.rxdb'));
      await db.close();
      expect(File(at('db.txt')).readAsStringSync(), contains('after.rxdb'));
    }, testOn: 'vm');
  });

  test('conflict errors do not reveal the key', () async {
    final ReaxDB db = await openAt(at('private'));
    await expectLater(
      db.transaction<void>(
        (ReaxTransaction tx) async {
          await tx.get<Object?>('user:ada@example.com');
          await db.put('user:ada@example.com', 1);
          await tx.put('z', 1);
        },
        isolationLevel: IsolationLevel.optimistic,
        maxAttempts: 1,
      ),
      throwsA(
        isA<TransactionConflictException>().having(
          (TransactionConflictException e) => e.message,
          'message',
          isNot(contains('ada@example.com')),
        ),
      ),
    );
  });

  test('a database is released when its isolate ends without close', () async {
    final String path = at('orphan');
    await expectLater(
      Isolate.run(() async {
        final ReaxDB db = await ReaxDB.open(
          path: path,
          background: true,
          logOutputs: <LogOutput>[],
        );
        await db.put('a', 1);
        throw StateError('ended before close');
      }),
      throwsStateError,
    );
    final Stopwatch waited = Stopwatch()..start();
    ReaxDB? db;
    while (db == null) {
      try {
        db = await openAt(path);
      } on DatabaseLockedException {
        if (waited.elapsed > const Duration(seconds: 20)) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
    expect(await db.get<int>('a'), 1);
  }, testOn: 'vm');
}
