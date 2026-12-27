// Runs the database inside a real app, on a real device or simulator:
//
//   flutter test integration_test -d macos
//
// `dart test` in the package covers the behaviour. This covers what it
// cannot: the native file calls, the app's storage directory and the
// background isolate on each platform.
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';

EncryptionConfig _key(int seed) => EncryptionConfig.aes256(
  key: Uint8List.fromList(List<int>.generate(32, (int i) => i + seed)),
);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;

  setUpAll(() async {
    final Directory support = await getApplicationSupportDirectory();
    root = await support.createTemp('engine_test_');
  });

  tearDownAll(() => root.delete(recursive: true));

  final Map<String, EncryptionConfig> ciphers = <String, EncryptionConfig>{
    'plain': const EncryptionConfig.none(),
    'key': _key(1),
    'passphrase': EncryptionConfig.aes256FromPassphrase(passphrase: 'pw'),
  };

  for (final bool background in <bool>[false, true]) {
    for (final bool memory in <bool>[false, true]) {
      ciphers.forEach((String cipher, EncryptionConfig encryption) {
        final String name =
            '$cipher${background ? ' background' : ''}'
            '${memory ? ' keepInMemory' : ''}';
        testWidgets(name, (WidgetTester tester) async {
          await tester.runAsync(
            () => _exercise(
              '${root.path}/${name.replaceAll(' ', '_')}',
              background: background,
              memory: memory,
              encryption: encryption,
            ),
          );
        });
      });
    }
  }

  testWidgets('a background database leaves the UI isolate free', (
    WidgetTester tester,
  ) async {
    await tester.runAsync(() async {
      for (final bool background in <bool>[false, true]) {
        final ReaxDB db = await ReaxDB.open(
          path: '${root.path}/stall_$background',
          background: background,
        );
        final Stopwatch clock = Stopwatch()..start();
        Duration last = Duration.zero;
        Duration worst = Duration.zero;
        final Timer ticks = Timer.periodic(const Duration(milliseconds: 4), (
          _,
        ) {
          final Duration now = clock.elapsed;
          if (now - last > worst) worst = now - last;
          last = now;
        });
        for (int batch = 0; batch < 60; batch++) {
          await db.putBatch(<String, Object?>{
            for (int i = 0; i < 500; i++)
              'doc:${batch * 500 + i}': <String, Object?>{
                'n': i,
                's': 'x' * 100,
              },
          });
        }
        ticks.cancel();
        debugPrint(
          'background: $background, 30,000 documents in '
          '${clock.elapsedMilliseconds} ms, longest pause '
          '${worst.inMilliseconds} ms',
        );
        expect(await db.query('doc').count(), 30000);
        await db.close();
      }
    });
  });
}

Future<void> _exercise(
  String path, {
  required bool background,
  required bool memory,
  required EncryptionConfig encryption,
}) async {
  Future<ReaxDB> open() => ReaxDB.open(
    path: path,
    background: background,
    keepInMemory: memory,
    encryption: encryption,
  );

  ReaxDB db = await open();
  int events = 0;
  final StreamSubscription<DatabaseChangeEvent> subscription = db
      .watchCollection('users')
      .listen((_) => events++);
  await db.createIndex('users', <String>['city']);
  await db.putBatch(<String, Object?>{
    for (int i = 0; i < 1000; i++)
      'users:$i': <String, Object?>{
        'n': i,
        'city': i.isEven ? 'Bogotá' : '東京🗼',
      },
  });
  await db.put('max', 9223372036854775807);
  await db.put('bytes', Uint8List.fromList(<int>[0, 255, 1]));
  expect(await db.query('users').whereEquals('city', '東京🗼').count(), 500);
  await db.transaction((ReaxTransaction tx) async {
    await tx.put('counter', 1);
    await tx.delete('users:0');
  });
  await expectLater(open(), throwsA(isA<DatabaseLockedException>()));
  await db.compact();
  await db.close();
  await subscription.cancel();
  expect(events, 1001);

  db = await open();
  expect(await db.get<int>('counter'), 1);
  expect(await db.get<int>('max'), 9223372036854775807);
  expect(await db.get<List<int>>('bytes'), <int>[0, 255, 1]);
  if (memory) expect(db.getSync<int>('counter'), 1);
  expect(await db.query('users').whereEquals('city', 'Bogotá').count(), 499);

  db = await db.rekey(_key(7));
  expect(await db.query('users').count(), 999);
  final String archive = '$path.rxdb';
  await db.exportTo(archive);
  await db.close();
  final ReaxDB restored = await ReaxDB.importFrom(
    archivePath: archive,
    path: '$path-restored',
  );
  expect(await restored.query('users').count(), 999);
  await restored.close();
}
