/// What a crash leaves between the steps of a restore, a rekey or a 1.x
/// migration, seen by the calls that look at a database without opening it.
@TestOn('vm')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/temp_dir.dart';

void main() {
  late Directory root;
  late String path;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_swap_');
    path = '${root.path}/db';
  });
  tearDown(() async {
    await ReaxDB.closeAll();
    await deleteTempDirectory(root);
  });

  Future<void> create(String at, String value) async {
    final ReaxDB db = await ReaxDB.open(path: at);
    await db.put('a', value);
    await db.close();
  }

  Future<String?> valueIn(String at) async {
    final ReaxDB db = await ReaxDB.open(path: at);
    final String? value = await db.get<String>('a');
    await db.close();
    return value;
  }

  int now() => DateTime.now().microsecondsSinceEpoch;

  Future<void> moveAside() => Directory(path).rename('$path.replaced-${now()}');

  /// A complete restore that was not moved into place.
  Future<void> stage(String value) async {
    final String staged = '$path.importing-${now()}';
    await create(staged, value);
    await File('$staged/RESTORE_COMPLETE').create();
  }

  Future<void> stageMigration(String value) async {
    final String staged = '$path.reaxdb-migrating';
    await create(staged, value);
    await File('$staged/.reaxdb-migration-complete').create();
  }

  Future<Uint8List> archive(String value) async {
    await create('${root.path}/other', value);
    final ReaxDB other = await ReaxDB.open(path: '${root.path}/other');
    final Uint8List bytes = await other.exportToBytes();
    await other.close();
    return bytes;
  }

  final Map<String, Future<void> Function()> cuts =
      <String, Future<void> Function()>{
        'moved aside': () async {
          await create(path, 'original');
          await moveAside();
        },
        'restored, not in place': () async {
          await create(path, 'old');
          await stage('original');
          await moveAside();
        },
        'migrated, not in place': () => stageMigration('original'),
      };

  for (final MapEntry<String, Future<void> Function()> cut in cuts.entries) {
    group('a database ${cut.key}', () {
      setUp(cut.value);

      test('exists, and looking changes nothing', () async {
        final int before = root.listSync().length;
        expect(await ReaxDB.databaseExists(path), isTrue);
        expect(root.listSync(), hasLength(before));
        expect(await valueIn(path), 'original');
      });

      test('is not replaced by a restore without overwrite', () async {
        final Uint8List bytes = await archive('seed');
        await expectLater(
          ReaxDB.importFromBytes(bytes, path: path),
          throwsA(isA<DatabaseLockedException>()),
        );
        expect(await valueIn(path), 'original');
      });

      test('is replaced by a restore with overwrite', () async {
        final Uint8List bytes = await archive('seed');
        await (await ReaxDB.importFromBytes(
          bytes,
          path: path,
          overwrite: true,
        )).close();
        expect(await valueIn(path), 'seed');
        expect(await valueIn(path), 'seed');
      });

      test('is deleted for good', () async {
        expect(await ReaxDB.deleteDatabase(path), isTrue);
        expect(await ReaxDB.databaseExists(path), isFalse);
        expect(await valueIn(path), isNull);
      });
    });
  }

  test('deleteDatabase also deletes a migrated copy next to it', () async {
    await create(path, 'original');
    await stageMigration('migrated');
    // Neither is chosen by opening it.
    await expectLater(
      ReaxDB.open(path: path),
      throwsA(isA<DatabaseLockedException>()),
    );
    expect(await ReaxDB.deleteDatabase(path), isTrue);
    expect(root.listSync(), isEmpty);
  });

  test('deleteDatabase also deletes a complete restore of it', () async {
    await create(path, 'original');
    await stage('restored');
    expect(await ReaxDB.deleteDatabase(path), isTrue);
    expect(await ReaxDB.databaseExists(path), isFalse);
    expect(root.listSync(), isEmpty);
  });

  test('deleteDatabase leaves a restore in progress alone', () async {
    await create(path, 'original');
    final Directory staging = await Directory(
      '$path.importing-${now()}',
    ).create();
    expect(await ReaxDB.deleteDatabase(path), isTrue);
    expect(staging.existsSync(), isTrue);
  });

  test('other directories next to it are not a database', () async {
    await Directory('$path.replaced-notes').create();
    await Directory('$path.importing-${now()}').create();
    expect(await ReaxDB.databaseExists(path), isFalse);
  });

  test('a swap is finished whatever the clock said', () async {
    await create(path, 'original');
    // Two minutes after the clock of a device without battery started.
    await Directory(path).rename('$path.replaced-120000000');
    expect(await valueIn(path), 'original');
  });

  test('databases with a similar name are left alone', () async {
    final List<String> others = <String>[
      '$path.replaced-2',
      '$path.replaced-20261227',
      '$path.importing-2',
    ];
    for (final String other in others) {
      await create(other, 'mine');
    }
    expect(await ReaxDB.databaseExists(path), isFalse);
    expect(await valueIn(path), isNull);
    expect(await ReaxDB.deleteDatabase(path), isTrue);
    for (final String other in others) {
      expect(await valueIn(other), 'mine');
    }
  });
}
