/// Reads of many entries at once: they must give exactly what reading one
/// entry at a time gives.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/storage/lsm_storage_engine.dart';
import 'package:reaxdb_dart/src/core/storage/lsm_tree.dart';
import 'package:reaxdb_dart/src/core/storage/sstable.dart';
import 'package:reaxdb_dart/src/core/storage/storage_engine.dart';
import 'package:test/test.dart';

Uint8List _b(String s) => Uint8List.fromList(utf8.encode(s));

String _k(int i) => 'k${i.toString().padLeft(5, '0')}';

int _fingerprint(Uint8List bytes) {
  int h = 0x811c9dc5;
  for (final int byte in bytes) {
    h = ((h ^ byte) * 0x01000193) & 0xFFFFFFFF;
  }
  return h;
}

void main() {
  late Directory dir;
  setUp(() => dir = Directory.systemTemp.createTempSync('reax_chunks_'));
  tearDown(() => dir.deleteSync(recursive: true));

  /// Even numbers of `[0, 2 * count)`, every seventh one deleted.
  Future<SSTable> table(int count, {int valueLength = 20}) => SSTable.create(
    filePath: p.join(dir.path, 't.sst'),
    entries: <SSTableEntry>[
      for (int i = 0; i < count; i++)
        i % 7 == 3
            ? SSTableEntry.tombstone(_b(_k(2 * i)))
            : SSTableEntry(_b(_k(2 * i)), _b('$i'.padRight(valueLength, '.'))),
    ],
  );

  for (final (int count, int valueLength) in const <(int, int)>[
    (1, 5),
    (16, 5),
    (17, 5),
    (300, 20),
    (900, 900),
  ]) {
    test('a table of $count gives every range in lists', () async {
      final SSTable t = await table(count, valueLength: valueLength);
      final List<String> all = <String>[
        for (int i = 0; i < count; i++) _k(2 * i),
      ];
      final Random random = Random(count);
      for (int round = 0; round < 60; round++) {
        String? bound() =>
            random.nextInt(4) == 0 ? null : _k(random.nextInt(2 * count + 3));
        final String? start = bound();
        final String? end = bound();
        final bool reverse = random.nextBool();
        final int? limitHint = random.nextBool() ? null : random.nextInt(40);
        final List<String> expected = <String>[
          for (final String key in reverse ? all.reversed : all)
            if ((start == null || key.compareTo(start) >= 0) &&
                (end == null || key.compareTo(end) < 0))
              key,
        ];
        final List<String> found = <String>[];
        await for (final List<SSTableEntry> entries in t.rangeChunks(
          startKey: start == null ? null : _b(start),
          endKey: end == null ? null : _b(end),
          reverse: reverse,
          limitHint: limitHint,
        )) {
          expect(entries, isNotEmpty);
          for (final SSTableEntry entry in entries) {
            found.add(utf8.decode(entry.key));
            final int i = int.parse(found.last.substring(1)) ~/ 2;
            expect(entry.isTombstone, i % 7 == 3);
            if (!entry.isTombstone) {
              expect(utf8.decode(entry.value!), startsWith('$i.'));
            }
          }
        }
        expect(found, expected, reason: '$start..$end reverse: $reverse');
      }
      await t.close();
    });

    test('a table of $count gives many keys at once', () async {
      final SSTable t = await table(count, valueLength: valueLength);
      final Random random = Random(count);
      for (int round = 0; round < 40; round++) {
        final List<Uint8List> keys = <Uint8List>[
          for (int i = random.nextInt(60); i >= 0; i--)
            _b(_k(random.nextInt(2 * count + 3))),
        ];
        final List<int> order = List<int>.generate(keys.length, (int i) => i)
          ..sort(
            (int a, int b) =>
                utf8.decode(keys[a]).compareTo(utf8.decode(keys[b])),
          );
        final List<SSTableEntry?> found = List<SSTableEntry?>.filled(
          keys.length,
          null,
        );
        await t.getMany(keys, order, (int index, SSTableEntry entry) {
          expect(found[index], isNull);
          found[index] = entry;
        });
        for (int i = 0; i < keys.length; i++) {
          final SSTableEntry? one = await t.get(keys[i]);
          expect(found[i]?.key, one?.key);
          expect(found[i]?.value, one?.value);
        }
      }
      await t.close();
    });
  }

  test('keys with the same fingerprint in one block stay apart', () async {
    // Two such keys, made neighbours by a name nothing else has.
    final Map<int, String> seen = <int, String>{};
    late (String, String) twins;
    for (int i = 0; ; i++) {
      final String key = 'x$i';
      final String? twin = seen[_fingerprint(_b(key))];
      if (twin != null) {
        twins = (twin, key);
        break;
      }
      seen[_fingerprint(_b(key))] = key;
    }
    final List<String> names = <String>[twins.$1, twins.$2]..sort();
    final SSTable t = await SSTable.create(
      filePath: p.join(dir.path, 't.sst'),
      entries: <SSTableEntry>[
        for (final String name in names) SSTableEntry(_b(name), _b('v$name')),
      ],
    );
    final Map<int, String> found = <int, String>{};
    await t.getMany(
      <Uint8List>[_b(names[0]), _b(names[1])],
      <int>[0, 1],
      (int index, SSTableEntry entry) =>
          found[index] = utf8.decode(entry.value!),
    );
    expect(found, <int, String>{0: 'v${names[0]}', 1: 'v${names[1]}'});
    expect(utf8.decode((await t.get(_b(names[1])))!.value!), 'v${names[1]}');
    await t.close();
  });

  test('a damaged entry fails the read of many', () async {
    final SSTable t = await table(300);
    final File file = File(t.path);
    final Uint8List bytes = file.readAsBytesSync();
    final int at = latin1.decode(bytes).indexOf('100.....');
    bytes[at] ^= 1;
    file.writeAsBytesSync(bytes);
    final SSTable damaged = await SSTable.open(t.path);
    Future<void> read(int i) =>
        damaged.getMany(<Uint8List>[_b(_k(2 * i))], <int>[0], (_, _) {});
    await read(98);
    await expectLater(read(100), throwsA(isA<CorruptionException>()));
    await expectLater(
      damaged.rangeChunks().drain<void>(),
      throwsA(isA<CorruptionException>()),
    );
    await damaged.close();
    await t.close();
  });

  test('a merge gives the newest entry of each key once', () async {
    for (int seed = 0; seed < 200; seed++) {
      final Random random = Random(seed);
      final bool reverse = random.nextBool();
      final Map<String, String> expected = <String, String>{};
      final List<Stream<List<SSTableEntry>>> sources =
          <Stream<List<SSTableEntry>>>[];
      for (int s = 0, n = random.nextInt(5); s < n; s++) {
        final List<String> keys = <String>{
          for (int i = random.nextInt(30); i > 0; i--) _k(random.nextInt(40)),
        }.toList()..sort();
        final List<List<SSTableEntry>> lists = <List<SSTableEntry>>[];
        for (final String key in reverse ? keys.reversed : keys) {
          if (lists.isEmpty || random.nextInt(3) == 0) {
            lists.add(<SSTableEntry>[]);
          }
          lists.last.add(SSTableEntry(_b(key), _b('$s')));
          expected.putIfAbsent(key, () => '$s');
        }
        sources.add(Stream<List<SSTableEntry>>.fromIterable(lists));
      }
      final List<List<SSTableEntry>> merged = await LsmTree.mergeChunks(
        sources,
        reverse: reverse,
      ).toList();
      expect(merged.every((List<SSTableEntry> l) => l.isNotEmpty), isTrue);
      final List<String> order = expected.keys.toList()..sort();
      expect(
        <String>[
          for (final List<SSTableEntry> list in merged)
            for (final SSTableEntry e in list)
              '${utf8.decode(e.key)}=${utf8.decode(e.value!)}',
        ],
        <String>[
          for (final String key in reverse ? order.reversed : order)
            '$key=${expected[key]}',
        ],
        reason: 'seed $seed',
      );
    }
  });

  test('a merge that is cancelled or fails cancels its sources', () async {
    int cancelled = 0;
    Stream<List<SSTableEntry>> source(List<int> keys, {bool fails = false}) {
      late final StreamController<List<SSTableEntry>> c;
      c = StreamController<List<SSTableEntry>>(
        onListen: () {
          for (final int key in keys) {
            c.add(<SSTableEntry>[SSTableEntry(_b(_k(key)), _b(''))]);
          }
          if (fails) c.addError(StateError('read failed'));
        },
        onCancel: () => cancelled++,
      );
      return c.stream;
    }

    await LsmTree.mergeChunks(<Stream<List<SSTableEntry>>>[
      source(<int>[1, 3]),
      source(<int>[2, 4]),
    ]).first;
    expect(cancelled, 2);
    await expectLater(
      LsmTree.mergeChunks(<Stream<List<SSTableEntry>>>[
        source(<int>[1, 3, 5]),
        source(<int>[2], fails: true),
      ]).drain<void>(),
      throwsStateError,
    );
    expect(cancelled, 4);
  });

  test('the engine reads many keys from every place at once', () async {
    final LsmStorageEngine engine = await LsmStorageEngine.open(
      directory: p.join(dir.path, 'db'),
      memtableSizeBytes: 4 * 1024,
      l0CompactionTrigger: 3,
      baseLevelTargetBytes: 4 * 1024,
      levelSizeMultiplier: 2,
      targetTableBytes: 2 * 1024,
      syncMode: SyncMode.none,
    );
    final Random random = Random(5);
    final Map<String, String> model = <String, String>{};
    for (int round = 0; round < 120; round++) {
      for (int i = 0; i < 40; i++) {
        final String key = _k(random.nextInt(600));
        if (random.nextInt(4) == 0) {
          model.remove(key);
          await engine.delete(_b(key));
        } else {
          model[key] = 'v$round-$i';
          await engine.put(_b(key), _b(model[key]!));
        }
      }
      final List<String> keys = <String>[
        for (int i = random.nextInt(80); i > 0; i--) _k(random.nextInt(620)),
      ];
      final List<String?> expected = <String?>[
        for (final String key in keys) model[key],
      ];
      final Future<List<Uint8List?>> read = engine.getMany(<Uint8List>[
        for (final String key in keys) _b(key),
      ]);
      // Written after the read began: not in its answer.
      if (keys.isNotEmpty) {
        model[keys.first] = 'later';
        await engine.put(_b(keys.first), _b('later'));
      }
      expect(<String?>[
        for (final Uint8List? value in await read)
          value == null ? null : utf8.decode(value),
      ], expected);
      final int? limit = random.nextBool() ? null : 1 + random.nextInt(400);
      final bool reverse = random.nextBool();
      final List<String> order = model.keys.toList()..sort();
      final Iterable<String> live = reverse ? order.reversed : order;
      expect(
        <String>[
          await for (final List<KeyValue> pairs in engine.scanChunks(
            limit: limit,
            reverse: reverse,
          ))
            for (final KeyValue pair in pairs)
              '${utf8.decode(pair.key)}=${utf8.decode(pair.value)}',
        ],
        <String>[
          for (final String key in limit == null ? live : live.take(limit))
            '$key=${model[key]}',
        ],
      );
    }
    expect(engine.stats.levelTableCounts.length, greaterThan(2));
    await engine.close();
  });

  for (final bool encrypted in <bool>[false, true]) {
    test('getBatch gives what get gives (encrypted: $encrypted)', () async {
      final ReaxDB db = await ReaxDB.open(
        path: p.join(dir.path, 'db'),
        encryption: encrypted
            ? EncryptionConfig.aes256(key: Uint8List(32))
            : const EncryptionConfig.none(),
      );
      await db.putBatch(<String, Object?>{
        for (int i = 0; i < 700; i++) 'k$i': i,
      });
      await db.compact();
      await db.put('k3', 'new');
      await db.delete('k4');
      await db.put('k5', 5, ttl: const Duration(milliseconds: 1));
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final List<String> keys = <String>[
        for (int i = 699; i >= 0; i--) 'k$i',
        'k3',
        'absent',
      ];
      for (int round = 0; round < 2; round++) {
        final Map<String, Object?> all = await db.getBatch<Object>(keys);
        expect(all.keys, <String>[...keys.take(700), 'absent']);
        for (final String key in all.keys) {
          expect(all[key], await db.get<Object>(key), reason: key);
        }
        expect(all['k3'], 'new');
        expect(all['k4'], isNull);
        expect(all['k5'], isNull);
      }
      await expectLater(
        db.getBatch<int>(<String>['k1', 'k3']),
        throwsA(isA<ReaxDbException>()),
      );
      await db.close();
      expect(() => db.getBatch<int>(<String>['k1']), throwsA(anything));
    });
  }

  test('a read cancelled at any moment keeps no table', () async {
    final List<KeyRange> ranges = <KeyRange>[
      (start: _b(_k(0)), end: _b(_k(1500))),
      (start: _b(_k(1600)), end: _b(_k(1700))),
    ];
    for (int wait = -1; wait < 12; wait++) {
      final Directory root = Directory(p.join(dir.path, 'engine$wait'));
      final LsmStorageEngine engine = await LsmStorageEngine.open(
        directory: root.path,
      );
      Future<void> fill(int from, int to) => engine.writeBatch(<WriteOp>[
        for (int i = from; i < to; i++) WriteOp.put(_b(_k(i)), Uint8List(20)),
      ]);
      await fill(0, 2000);
      await engine.compact();
      await fill(0, 1000);
      await engine.flush();
      for (final Stream<List<KeyValue>> read in <Stream<List<KeyValue>>>[
        engine.scanRangeChunks(ranges),
        engine.scanChunks(),
      ]) {
        final StreamSubscription<List<KeyValue>> reading = read.listen((_) {});
        for (int i = 0; i <= wait; i++) {
          await null;
        }
        await reading.cancel();
      }
      await fill(0, 10);
      await engine.compact();
      final Directory tables = Directory(p.join(root.path, 'tables'));
      int files() =>
          tables.listSync().where((e) => e.path.endsWith('.sst')).length;
      for (int i = 0; i < 100 && files() > 1; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(files(), engine.stats.sstableCount, reason: 'after $wait turns');
      await engine.close();
    }
  });

  test('a write during a read of many never leaves an old value', () async {
    final ReaxDB db = await ReaxDB.open(path: p.join(dir.path, 'db'));
    final List<String> keys = <String>[for (int i = 0; i < 200; i++) 'k$i'];
    await db.putBatch(<String, Object?>{for (final String k in keys) k: 0});
    await db.compact();
    await db.close();
    int stale = 0;
    for (int round = 1; round <= 30; round++) {
      final ReaxDB again = await ReaxDB.open(path: p.join(dir.path, 'db'));
      final Future<Map<String, int?>> read = again.getBatch<int>(keys);
      final Future<void> write = again.put('k7', round);
      await Future.wait(<Future<void>>[read, write]);
      if (await again.get<int>('k7') != round) stale++;
      await again.close();
    }
    expect(stale, 0);
  });
}
