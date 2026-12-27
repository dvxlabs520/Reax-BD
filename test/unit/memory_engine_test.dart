/// The in-memory engine a browser uses, against a plain sorted map, with a
/// log that sometimes refuses to store.
library;

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/storage/memory_engine.dart';
import 'package:reaxdb_dart/src/core/storage/memtable.dart';
import 'package:reaxdb_dart/src/core/storage/storage_engine.dart';
import 'package:reaxdb_dart/src/core/util/byte_key.dart';
import 'package:test/test.dart';

final class _Log implements EntryLog {
  final Map<ByteKey, Uint8List> stored = <ByteKey, Uint8List>{};
  bool fail = false;
  int syncs = 0;
  bool closed = false;

  @override
  Future<void> commit(List<WriteOp> ops) async {
    await null;
    if (fail) throw const StorageException('no room');
    for (final WriteOp op in ops) {
      if (op.isDelete) {
        stored.remove(ByteKey(op.key));
      } else {
        stored[ByteKey(op.key)] = op.value!;
      }
    }
  }

  @override
  Future<void> sync() async => syncs++;

  @override
  Future<void> close() async => closed = true;
}

Uint8List _bytes(String s) => Uint8List.fromList(s.codeUnits);

String _text(Uint8List b) => String.fromCharCodes(b);

void main() {
  for (int seed = 1; seed <= 20; seed++) {
    test('seed $seed', () async {
      final Random random = Random(seed);
      final _Log log = _Log();
      final MemoryEngine engine = MemoryEngine(
        MemTable(maxSizeBytes: 1 << 30),
        log,
      );
      final Map<String, String> model = <String, String>{};
      String key() => 'k${random.nextInt(60).toString().padLeft(2, '0')}';
      List<String> range(String? start, String? end) =>
          (model.keys.toList()..sort())
              .where(
                (String k) =>
                    (start == null || k.compareTo(start) >= 0) &&
                    (end == null || k.compareTo(end) < 0),
              )
              .map((String k) => '$k=${model[k]}')
              .toList();
      String show(KeyValue e) => '${_text(e.key)}=${_text(e.value)}';

      for (int step = 0; step < 200; step++) {
        final List<WriteOp> ops = <WriteOp>[];
        final Map<String, String?> changes = <String, String?>{};
        for (int i = random.nextInt(6); i >= 0; i--) {
          final String k = key();
          if (random.nextInt(3) == 0) {
            ops.add(WriteOp.delete(_bytes(k)));
            changes[k] = null;
          } else {
            final String value = '$step.$i';
            ops.add(WriteOp.put(_bytes(k), _bytes(value)));
            changes[k] = value;
          }
        }
        log.fail = random.nextInt(8) == 0;
        // A scan started before the write must not show any of it.
        final List<String> before = range(null, null);
        final StreamIterator<KeyValue> open = StreamIterator<KeyValue>(
          engine.scan(),
        );
        final List<String> seen = <String>[];
        for (int i = random.nextInt(5); i > 0 && await open.moveNext(); i--) {
          seen.add(show(open.current));
        }
        if (log.fail) {
          await expectLater(
            engine.writeBatch(ops),
            throwsA(isA<StorageException>()),
          );
        } else {
          await engine.writeBatch(ops);
          changes.forEach((String k, String? v) {
            if (v == null) {
              model.remove(k);
            } else {
              model[k] = v;
            }
          });
        }
        while (await open.moveNext()) {
          seen.add(show(open.current));
        }
        expect(seen, before, reason: 'step $step');

        final String? start = random.nextBool() ? key() : null;
        final String? end = random.nextBool() ? key() : null;
        final bool reverse = random.nextBool();
        final int? limit = random.nextBool() ? random.nextInt(10) : null;
        List<String> expected = range(start, end);
        if (reverse) expected = expected.reversed.toList();
        expect(
          await engine
              .scan(
                startKey: start == null ? null : _bytes(start),
                endKey: end == null ? null : _bytes(end),
                reverse: reverse,
                limit: limit,
              )
              .map(show)
              .toList(),
          expected.take(limit ?? 1000).toList(),
          reason: 'step $step, $start..$end reverse $reverse limit $limit',
        );
        final String one = key();
        final Uint8List? value = await engine.get(_bytes(one));
        expect(value == null ? null : _text(value), model[one]);
        expect(
          await engine
              .scanRanges(<KeyRange>[
                (start: _bytes('k30'), end: _bytes('k40')),
                (start: _bytes('k10'), end: _bytes('k20')),
              ])
              .map(show)
              .toList(),
          <String>[...range('k30', 'k40'), ...range('k10', 'k20')],
        );
      }
      expect(
        <String>[
          for (final MapEntry<ByteKey, Uint8List> e in log.stored.entries)
            '${e.key.asString}=${_text(e.value)}',
        ]..sort(),
        range(null, null),
      );
      expect(engine.stats.memtableEntries, model.length);
      expect(
        engine.stats.sstableSizeBytes,
        model.entries.fold<int>(
          0,
          (int sum, MapEntry<String, String> e) =>
              sum + e.key.length + e.value.length,
        ),
      );
      await engine.syncTo(SyncMode.os);
      expect(log.syncs, 0);
      await engine.syncTo(SyncMode.full);
      expect(log.syncs, 1);
      await engine.close();
      await engine.close();
      expect(log.closed, isTrue);
      expect(
        () => engine.get(_bytes('k')),
        throwsA(isA<DatabaseClosedException>()),
      );
    });
  }
}
