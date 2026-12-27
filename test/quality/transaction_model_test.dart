/// Concurrent transactions that move amounts between accounts: whatever the
/// interleaving, conflicts and retries, the total never changes, not even
/// for a reader in the middle or after the process is killed.
///
/// Every run uses the same seeds. To search further:
///
///     REAXDB_SEED=5000 REAXDB_RUNS=50 dart test test/quality/transaction_model_test.dart
@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/storage/io_faults.dart';
import 'package:test/test.dart';

import '../support/crash_copy.dart';

int _env(String name, int fallback) =>
    int.tryParse(Platform.environment[name] ?? '') ?? fallback;

const int _accounts = 8;
const int _initial = 100;

void main() {
  final int first = _env('REAXDB_SEED', 1);
  final int runs = _env('REAXDB_RUNS', 2);
  late Directory root;

  setUp(() => root = Directory.systemTemp.createTempSync('reaxdb_t_'));
  tearDown(() async {
    IoFaults.hook = null;
    await ReaxDB.closeAll();
    root.deleteSync(recursive: true);
  });

  Future<int> total(ReaxDB db) async {
    int sum = 0;
    int found = 0;
    await for (final ReaxEntry<Object?> e in db.scanPrefix<Object?>('m:')) {
      sum += e.value! as int;
      found++;
    }
    expect(found, _accounts);
    return sum;
  }

  for (int seed = first; seed < first + runs; seed++) {
    for (final IsolationLevel level in <IsolationLevel>[
      IsolationLevel.serializable,
      IsolationLevel.repeatableRead,
      IsolationLevel.optimistic,
    ]) {
      for (final (String mode, bool memory, bool background)
          in <(String, bool, bool)>[
            ('disk', false, false),
            ('memory', true, false),
            ('background', false, true),
          ]) {
        test('seed $seed, ${level.name}, $mode', () async {
          final Random random = Random(seed);
          Future<ReaxDB> open(String name) => ReaxDB.open(
            path: p.join(root.path, name),
            keepInMemory: memory,
            background: background,
            syncMode: SyncMode.os,
            memtableSizeBytes: 16 * 1024,
          );
          final ReaxDB db = await open('db');
          await db.putBatch(<String, Object?>{
            for (int i = 0; i < _accounts; i++) 'm:$i': _initial,
          });

          // Kills, as copies of the files just before a disk operation. The
          // engine of a background database is in another isolate, where
          // this hook does not reach.
          int copies = 0;
          int operations = 0;
          IoFaults.hook = (IoOp op, String path, int length) {
            if (++operations % 23 != 0 || copies == 4) return null;
            copyAsKilled(
              p.join(root.path, 'db'),
              p.join(root.path, 'copy${copies++}'),
            );
            return null;
          };

          int moved = 0;
          await Future.wait(<Future<void>>[
            for (int worker = 0; worker < 8; worker++)
              () async {
                for (int i = 0; i < 20; i++) {
                  final int from = random.nextInt(_accounts);
                  final int to = random.nextInt(_accounts);
                  if (from == to) continue;
                  final bool fails = random.nextInt(6) == 0;
                  try {
                    await db.transaction((ReaxTransaction tx) async {
                      final int a = (await tx.get<int>('m:$from'))!;
                      final int b = (await tx.get<int>('m:$to'))!;
                      await tx.put('m:$from', a - 1);
                      if (fails) throw const FormatException();
                      await tx.put('m:$to', b + 1);
                    }, isolationLevel: level);
                    moved++;
                  } on FormatException {
                    // Rolled back.
                  } on TransactionConflictException {
                    // Gave up: rolled back too.
                  } on DeadlockException {
                    // The same.
                  }
                }
              }(),
            () async {
              for (int i = 0; i < 20; i++) {
                expect(await total(db), _accounts * _initial);
              }
            }(),
          ]);
          IoFaults.hook = null;
          expect(moved, greaterThan(0));
          expect(await total(db), _accounts * _initial);
          await db.close();

          for (int i = 0; i < copies; i++) {
            final ReaxDB copy = await open('copy$i');
            expect(
              await total(copy),
              _accounts * _initial,
              reason: 'killed, copy $i',
            );
            await copy.close();
          }
        });
      }
    }
  }
}
