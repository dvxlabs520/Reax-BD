/// What only a browser does: IndexedDB, locks between pages, no files.
@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/platform/indexed_db.dart';
import 'package:test/test.dart';

import '../support/io_web.dart';

void main() {
  late Directory root;
  String at(String name) => '${root.path}/$name';

  setUp(() => root = Directory.systemTemp.createTempSync('reaxdb_web_'));
  tearDown(() async {
    await ReaxDB.closeAll();
    await root.delete();
  });

  /// What the browser holds for [path], read behind the database's back.
  Future<Map<String, Uint8List>> stored(String path) async {
    final Map<String, Uint8List> entries = <String, Uint8List>{};
    final IndexedDatabase database = (await IndexedDatabase.open(
      path,
      create: false,
    ))!;
    await database.load(
      (Uint8List key, Uint8List value) => entries[latin1.decode(key)] = value,
    );
    database.close();
    return entries;
  }

  test('an acknowledged write is in IndexedDB, in every sync mode', () async {
    for (final SyncMode mode in SyncMode.values) {
      final ReaxDB db = await ReaxDB.open(path: at(mode.name), syncMode: mode);
      final Random random = Random(mode.index);
      final Set<String> model = <String>{};
      for (int i = 0; i < 60; i++) {
        final String key = 'k${random.nextInt(20)}';
        if (random.nextInt(3) == 0) {
          await db.delete(key);
          model.remove(key);
        } else {
          await db.put(key, i, sync: SyncMode.values[random.nextInt(3)]);
          model.add(key);
        }
        expect((await stored(at(mode.name))).keys.toSet(), model);
      }
    }
  });

  test('a large database loads whole, in order', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    // More than two of the pieces it is loaded in.
    await db.putBatch(<String, Object?>{
      for (int i = 0; i < 10000; i++) 'k${i.toString().padLeft(5, '0')}': i,
    });
    await db.close();
    final ReaxDB again = await ReaxDB.open(path: at('db'));
    int next = 0;
    await for (final ReaxEntry<int> entry in again.scan<int>()) {
      expect(entry.value, next);
      expect(entry.key, 'k${next.toString().padLeft(5, '0')}');
      next++;
    }
    expect(next, 10000);
    final DatabaseInfo info = await again.info();
    expect(info.entryCount, 10000);
    expect(info.sizeBytes, greaterThan(10000 * 6));
  });

  test('integers, doubles and bytes come back as they were', () async {
    final List<Object?> values = <Object?>[
      0, 1, -1, 255, 4294967295, 4294967296, -4294967296, -4294967297, //
      9007199254740991, -9007199254740991, 1099511627775.5, -0.0, 0.1,
      1e300, double.infinity, double.negativeInfinity, double.maxFinite,
      9223372036854775808.0, -9223372036854775808.0,
      true, null, '', 'é😀', Uint8List(0),
      Uint8List.fromList(<int>[0, 255, 128]),
    ];
    final DateTime expires = DateTime.now().add(const Duration(days: 4000));
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    for (int i = 0; i < values.length; i++) {
      await db.put('v$i', values[i], ttl: const Duration(days: 4000));
    }
    await db.put('nan', double.nan);
    await db.close();
    final ReaxDB again = await ReaxDB.open(path: at('db'));
    for (int i = 0; i < values.length; i++) {
      final Object? value = await again.get<Object>('v$i');
      expect(value, values[i], reason: '${values[i]}');
      if (value is num) {
        expect(value.isNegative, (values[i]! as num).isNegative);
      }
    }
    expect((await again.get<num>('nan'))!.isNaN, isTrue);
    final ReaxEntry<Object?> entry = await again.scan<Object?>().firstWhere(
      (ReaxEntry<Object?> e) => e.key == 'v0',
    );
    expect(entry.expiresAt!.difference(expires).inMinutes.abs(), 0);
  });

  test('a value that is part of a larger buffer is stored alone', () async {
    final Uint8List large = Uint8List(1 << 20);
    await (await ReaxDB.open(path: at('db'))).close();
    final IndexedDatabase raw = (await IndexedDatabase.open(
      at('db'),
      create: false,
    ))!;
    await raw.commit(<(Uint8List, Uint8List?)>[
      (utf8.encode('part'), Uint8List.sublistView(large, 10, 20)),
    ], durable: false);
    raw.close();
    final Uint8List value = (await stored(at('db')))['part']!;
    expect(value.buffer.lengthInBytes, lessThan(100));
  });

  test('another page cannot open an open database', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    // What the lock of another tab looks like from here.
    expect(await PageLock.acquire(at('db')), isNull);
    await db.close();

    final PageLock other = (await PageLock.acquire(at('db')))!;
    await expectLater(
      ReaxDB.open(path: at('db')),
      throwsA(
        isA<DatabaseLockedException>().having(
          (DatabaseLockedException e) => e.message,
          'message',
          contains('another tab'),
        ),
      ),
    );
    await expectLater(
      ReaxDB.deleteDatabase(at('db')),
      throwsA(isA<DatabaseLockedException>()),
    );
    // A page that is going away: its lock is waited for.
    Timer(const Duration(milliseconds: 250), other.release);
    final ReaxDB again = await ReaxDB.open(path: at('db'));
    expect(await again.keys().isEmpty, isTrue);
  });

  test('clearing the site data is reported, not papered over', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.putBatch(<String, Object?>{'a': 1, 'b': 2});
    // Chrome closes the connections of a database deleted by the user;
    // deleting it from the page needs them closed first.
    debugDropConnection(at('db'));
    await IndexedDatabase.delete(at('db'));
    await expectLater(db.put('c', 3), throwsA(isA<StorageException>()));
    expect(await somethingAt(at('db')), isFalse);
    expect(await db.get<int>('a'), 1);
    expect(await db.exists('c'), isFalse);
    await db.close();
    final ReaxDB again = await ReaxDB.open(path: at('db'));
    expect(await again.keys().isEmpty, isTrue);
  });

  test('a dropped connection is opened again by the next write', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.put('a', 1);
    debugDropConnection(at('db'));
    await db.put('b', 2);
    await db.put('c', 3);
    expect((await stored(at('db'))).keys, <String>['a', 'b', 'c']);
    await db.close();
  });

  test('looking for a database does not create it', () async {
    expect(await ReaxDB.deleteDatabase(at('nothing')), isFalse);
    expect(await somethingAt(at('nothing')), isFalse);
  });

  test('paths are names: the address of the page plays no part', () async {
    final ReaxDB db = await ReaxDB.open(path: '${root.path}//x/../db');
    expect(db.path, at('db'));
    await expectLater(
      ReaxDB.open(path: at('db')),
      throwsA(isA<DatabaseLockedException>()),
    );
  });

  test('calls that need files say what to use instead', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await expectLater(
      db.exportTo('backup.rxdb'),
      throwsA(isA<UnsupportedApiException>()),
    );
    await expectLater(
      ReaxDB.importFrom(archivePath: 'backup.rxdb', path: at('x')),
      throwsA(isA<UnsupportedApiException>()),
    );
    expect(await ReaxDB.inspect1x(at('db')), isNull);
    await expectLater(
      ReaxDB.migrateFrom1x(sourcePath: at('db')),
      throwsA(isA<UnsupportedApiException>()),
    );
    // The database is still fine after the refusals.
    await db.put('a', 1);
    expect(await db.get<int>('a'), 1);
  });

  test('the browser derives the same key as Dart does', () async {
    final Uint8List salt = Uint8List.fromList(
      List<int>.generate(16, (int i) => i * 3),
    );
    for (final int length in <int>[16, 32, 48]) {
      expect(
        await KeyDerivation.deriveKeyInBackground(
          passphrase: 'pässword 😀',
          salt: salt,
          iterations: 1500,
          length: length,
        ),
        KeyDerivation.deriveKey(
          passphrase: 'pässword 😀',
          salt: salt,
          iterations: 1500,
          length: length,
        ),
      );
    }
  });

  test('a passphrase with the default iterations opens quickly', () async {
    final Stopwatch watch = Stopwatch()..start();
    final EncryptionConfig key = EncryptionConfig.aes256FromPassphrase(
      passphrase: 'secret',
    );
    final ReaxDB db = await ReaxDB.open(path: at('db'), encryption: key);
    await db.put('a', 'hidden');
    expect(await storedText(at('db')), isNot(contains('hidden')));
    await db.close();
    expect(watch.elapsedMilliseconds, lessThan(3000));
  });
}
