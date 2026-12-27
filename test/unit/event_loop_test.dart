/// Awaiting writes one after the other must let everything else in the
/// isolate run too: timers, messages and, in an app, frames.
library;

import 'dart:async';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_event_loop_');
  });

  tearDown(() async {
    await ReaxDB.closeAll();
    if (await root.exists()) await root.delete(recursive: true);
  });

  for (final SyncMode mode in <SyncMode>[SyncMode.full, SyncMode.os]) {
    for (final bool memory in <bool>[false, true]) {
      test('a long loop of awaited puts lets timers run '
          '(${mode.name}, keepInMemory: $memory)', () async {
        final ReaxDB db = await ReaxDB.open(
          path: p.join(root.path, 'db'),
          syncMode: mode,
          keepInMemory: memory,
        );
        bool stop = false;
        Timer(const Duration(milliseconds: 20), () => stop = true);
        // Far fewer than fit in the memtable, whose flush lets timers run.
        int puts = 0;
        while (!stop && puts < 60000) {
          await db.put('k:${puts++ % 1000}', <String, Object?>{'n': puts});
        }
        expect(stop, isTrue, reason: 'no timer ran during $puts writes');
        await db.close();
      });
    }
  }
}
