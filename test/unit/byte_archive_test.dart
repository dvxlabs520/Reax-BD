/// Backups held in memory and deleting a database: the calls an app in a
/// browser uses instead of files. They work the same everywhere.
library;

import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';
import '../support/temp_dir.dart';

void main() {
  for (final bool background in <bool>[false, true]) {
    group(background ? 'background engine' : 'in-process engine', () {
      late Directory root;
      String at(String name) => '${root.path}/$name';

      setUp(() async {
        root = await Directory.systemTemp.createTemp('reaxdb_bytes_');
      });
      tearDown(() async {
        await ReaxDB.closeAll();
        await deleteTempDirectory(root);
      });

      Future<ReaxDB> filled(String name) async {
        final ReaxDB db = await ReaxDB.open(
          path: at(name),
          background: background,
        );
        await db.createIndex('users', <String>['age']);
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 1200; i++)
            'users:$i': <String, dynamic>{'age': i % 7, 'name': 'n$i'},
        });
        return db;
      }

      test('exportToBytes and importFromBytes keep everything', () async {
        final ReaxDB db = await filled('a');
        final Uint8List bytes = await db.exportToBytes();
        final ReaxDB copy = await ReaxDB.importFromBytes(bytes, path: at('b'));
        expect((await copy.info()).entryCount, 1200);
        expect(copy.listIndexes(), hasLength(1));
        expect(
          await copy.query('users').whereEquals('age', 3).count(),
          await db.query('users').whereEquals('age', 3).count(),
        );
      });

      test('an encrypted archive needs its key', () async {
        final ReaxDB db = await filled('a');
        final EncryptionConfig key = EncryptionConfig.aes256FromPassphrase(
          passphrase: 'correct horse',
          iterations: 1000,
        );
        final Uint8List bytes = await db.exportToBytes(encryption: key);
        await expectLater(
          ReaxDB.importFromBytes(bytes, path: at('b')),
          throwsA(isA<EncryptionException>()),
        );
        expect(await somethingAt(at('b')), isFalse);
        final ReaxDB copy = await ReaxDB.importFromBytes(
          bytes,
          path: at('b'),
          archiveEncryption: key,
        );
        expect((await copy.info()).entryCount, 1200);
      });

      test('damaged bytes change nothing', () async {
        final ReaxDB db = await filled('a');
        final Uint8List bytes = await db.exportToBytes();
        final ReaxDB old = await ReaxDB.open(path: at('b'));
        await old.put('k', 'kept');
        await old.close();
        for (final Uint8List bad in <Uint8List>[
          Uint8List(0),
          Uint8List.fromList(<int>[1, 2, 3]),
          Uint8List.sublistView(bytes, 0, bytes.length - 1),
          Uint8List.fromList(bytes)..[bytes.length ~/ 2] ^= 1,
        ]) {
          await expectLater(
            ReaxDB.importFromBytes(bad, path: at('b'), overwrite: true),
            throwsA(isA<CorruptionException>()),
          );
        }
        final ReaxDB again = await ReaxDB.open(path: at('b'));
        expect(await again.get<String>('k'), 'kept');
      });

      test('a restore replaces a database only when told to', () async {
        final ReaxDB db = await filled('a');
        final Uint8List bytes = await db.exportToBytes();
        final ReaxDB target = await ReaxDB.open(path: at('b'));
        await target.put('old', true);
        await expectLater(
          ReaxDB.importFromBytes(bytes, path: at('b')),
          throwsA(isA<DatabaseLockedException>()),
        );
        await expectLater(
          ReaxDB.importFromBytes(bytes, path: at('b'), overwrite: true),
          throwsA(isA<DatabaseLockedException>()),
          reason: 'it is open',
        );
        await target.close();
        final ReaxDB restored = await ReaxDB.importFromBytes(
          bytes,
          path: at('b'),
          overwrite: true,
        );
        expect(await restored.exists('old'), isFalse);
        expect((await restored.info()).entryCount, 1200);
      });

      test('deleteDatabase deletes a closed database for good', () async {
        final ReaxDB db = await filled('a');
        await expectLater(
          ReaxDB.deleteDatabase(at('a')),
          throwsA(isA<DatabaseLockedException>()),
        );
        expect(await db.exists('users:1'), isTrue);
        expect(await ReaxDB.databaseExists(at('a')), isTrue);
        await db.close();
        expect(await ReaxDB.databaseExists(at('a')), isTrue);
        expect(await ReaxDB.deleteDatabase(at('a')), isTrue);
        expect(await ReaxDB.databaseExists(at('a')), isFalse);
        expect(await namesIn(root), isEmpty);
        expect(await ReaxDB.deleteDatabase(at('a')), isFalse);
        expect(await ReaxDB.deleteDatabase(at('never')), isFalse);
        expect(await namesIn(root), isEmpty);

        final ReaxDB again = await ReaxDB.open(path: at('a'));
        expect(await again.keys().isEmpty, isTrue);
        expect(again.listIndexes(), isEmpty);
      });

      test('deleteDatabase keeps files of the app', () async {
        await (await filled('a')).close();
        await File('${at('a')}/notes.txt').writeAsString('mine');
        await File('${at('a')}/wal/other.txt').writeAsString('mine');
        expect(await ReaxDB.deleteDatabase(at('a')), isTrue);
        expect(
          await namesIn(Directory(at('a'))),
          unorderedEquals(<String>['notes.txt', 'wal']),
        );
        expect(File('${at('a')}/wal/other.txt').existsSync(), isTrue);
        expect(await ReaxDB.deleteDatabase(at('a')), isFalse);

        await Directory('${at('a')}/wal').delete(recursive: true);
        final ReaxDB again = await ReaxDB.open(path: at('a'));
        expect(await again.keys().isEmpty, isTrue);
      }, testOn: 'vm');
    });
  }
}
