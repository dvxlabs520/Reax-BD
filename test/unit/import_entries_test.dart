import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';
import '../support/temp_dir.dart';

Stream<MapEntry<String, Object?>> source(Map<String, Object?> entries) =>
    Stream<MapEntry<String, Object?>>.fromIterable(entries.entries);

void main() {
  for (final bool background in <bool>[false, true]) {
    group(background ? 'background engine' : 'in-process engine', () {
      late Directory root;
      late ReaxDB db;

      setUp(() async {
        root = await Directory.systemTemp.createTemp('reaxdb_import_');
        db = await ReaxDB.open(
          path: '${root.path}/db',
          syncMode: SyncMode.none,
          background: background,
        );
      });

      tearDown(() async {
        await ReaxDB.closeAll();
        await deleteTempDirectory(root);
      });

      test('imports in batches and reports progress', () async {
        final List<ImportReport> progress = <ImportReport>[];
        final ImportReport report = await db.importEntries(
          source(<String, Object?>{
            for (int i = 0; i < 2500; i++) 'items:$i': {'n': i},
          }),
          batchSize: 500,
          onProgress: progress.add,
        );
        expect(report.imported, 2500);
        expect(report.failed, 0);
        expect(report.isComplete, isTrue);
        expect(progress.map((ImportReport p) => p.processed), <int>[
          500,
          1000,
          1500,
          2000,
          2500,
        ]);
        expect(await db.get<Map<String, dynamic>>('items:2499'), {'n': 2499});
        expect((await db.info()).entryCount, 2500);
      });

      test('bad entries are reported and the rest is written', () async {
        final ImportReport report = await db.importEntries(
          source(<String, Object?>{
            'ok:1': 1,
            '': 'empty key',
            'bad:value': DateTime(2026),
            'ok:2': 'two',
            '\u0000internal': 'reserved key',
            'ok:3': <String, dynamic>{'nested': true},
          }),
          batchSize: 10,
        );
        expect(report.imported, 3);
        expect(report.failed, 3);
        expect(
          report.failures.map((ImportFailure f) => f.key),
          containsAll(<String>['', 'bad:value', '\u0000internal']),
        );
        expect(
          report.failures
              .firstWhere((ImportFailure f) => f.key == 'bad:value')
              .error,
          isA<SerializationException>(),
        );
        expect(await db.get<String>('ok:2'), 'two');
        expect(await db.exists('bad:value'), isFalse);
      });

      test('skipExisting leaves existing keys alone', () async {
        await db.put('a', 'mine');
        final ImportReport report = await db.importEntries(
          source(<String, Object?>{'a': 'theirs', 'b': 'new'}),
          skipExisting: true,
        );
        expect(report.imported, 1);
        expect(report.skipped, 1);
        expect(await db.get<String>('a'), 'mine');
        expect(await db.get<String>('b'), 'new');
      });

      test('running an import again is safe', () async {
        final Map<String, Object?> data = <String, Object?>{
          for (int i = 0; i < 300; i++) 'k:$i': i,
        };
        await db.importEntries(source(data), batchSize: 100);
        final ImportReport again = await db.importEntries(
          source(data),
          batchSize: 100,
        );
        expect(again.imported, 300);
        expect((await db.info()).entryCount, 300);
      });

      test('a key repeated in the source keeps its last value', () async {
        final ImportReport report = await db.importEntries(
          Stream<MapEntry<String, Object?>>.fromIterable(
            const <MapEntry<String, Object?>>[
              MapEntry<String, Object?>('k', 1),
              MapEntry<String, Object?>('k', 2),
            ],
          ),
        );
        expect(report.imported, 2);
        expect(await db.get<int>('k'), 2);
      });

      test('only the first failures are kept, all are counted', () async {
        final ImportReport report = await db.importEntries(
          source(<String, Object?>{
            for (int i = 0; i < 1200; i++) 'bad:$i': DateTime(2026),
          }),
        );
        expect(report.failed, 1200);
        expect(report.failures, hasLength(ImportReport.maxRecordedFailures));
      });

      test('batchSize must be positive', () async {
        await expectLater(
          db.importEntries(source(<String, Object?>{}), batchSize: 0),
          throwsArgumentError,
        );
      });
    });
  }
}
