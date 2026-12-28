/// Opens databases and archives written by every released 2.x version.
///
/// The fixtures come from the real packages on pub.dev; see
/// `tool/quality/make_fixtures.dart`, to run after each release.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

final Map<String, EncryptionConfig> _modes = <String, EncryptionConfig>{
  'none': const EncryptionConfig.none(),
  'aes256': EncryptionConfig.aes256(
    key: Uint8List.fromList(List<int>.generate(32, (int i) => i)),
  ),
  'passphrase': EncryptionConfig.aes256FromPassphrase(
    passphrase: 'fixture',
    iterations: 10000,
  ),
  'obfuscation': EncryptionConfig.obfuscation(
    key: Uint8List.fromList(utf8.encode('fixture')),
  ),
};

void main() {
  final List<File> fixtures =
      Directory('test/fixtures/compat').listSync().whereType<File>().toList()
        ..sort((File a, File b) => a.path.compareTo(b.path));

  test('there is a fixture of every kind of file written so far', () {
    final Set<String> versions = <String>{
      for (final File f in fixtures) p.basename(f.path).split('.json').first,
    };
    expect(
      versions,
      containsAll(<String>[
        '2.0.0',
        '2.1.1',
        '2.5.0',
        '2.6.0',
        '2.7.0',
        '2.8.1',
      ]),
    );
  });

  for (final File fixture in fixtures) {
    final String version = p.basename(fixture.path).split('.json').first;
    group('written by $version:', () {
      late Directory root;
      late Map<String, dynamic> expected;

      setUp(() {
        root = Directory.systemTemp.createTempSync('reaxdb_compat_');
        final Map<String, dynamic> files =
            jsonDecode(utf8.decode(gzip.decode(fixture.readAsBytesSync())))
                as Map<String, dynamic>;
        for (final MapEntry<String, dynamic> e in files.entries) {
          File(p.joinAll(<String>[root.path, ...e.key.split('/')]))
            ..createSync(recursive: true)
            ..writeAsBytesSync(base64Decode(e.value as String));
        }
        expected =
            jsonDecode(
                  File(p.join(root.path, 'expected.json')).readAsStringSync(),
                )
                as Map<String, dynamic>;
      });

      tearDown(() async {
        await ReaxDB.closeAll();
        root.deleteSync(recursive: true);
      });

      for (final String mode in _modes.keys) {
        Map<String, Object?> model() => <String, Object?>{
          for (final MapEntry<String, dynamic> e
              in (expected[mode] as Map<String, dynamic>).entries)
            e.key: (e.value as Map<String, dynamic>).containsKey('bytes')
                ? Uint8List.fromList(
                    ((e.value as Map<String, dynamic>)['bytes']
                            as List<dynamic>)
                        .cast<int>(),
                  )
                : (e.value as Map<String, dynamic>)['value'],
        };

        Future<ReaxDB> open(String name, {bool memory = false}) => ReaxDB.open(
          path: p.join(root.path, name),
          encryption: _modes[mode]!,
          syncMode: SyncMode.os,
          memtableSizeBytes: 3000,
          keepInMemory: memory,
          logOutputs: <LogOutput>[],
        );

        for (final String state in <String>['clean', 'crash']) {
          test('$mode, $state', () async {
            final String name = '$mode-$state';
            final Map<String, Object?> want = model();
            ReaxDB db = await open(name);
            await _check(db, want);
            expect(await db.exists('past'), isFalse);
            // It goes on working as a database of this version.
            await db.put('users:1', <String, dynamic>{'age': 5, 'city': 'New'});
            want['users:1'] = <String, dynamic>{'age': 5, 'city': 'New'};
            await db.delete('text');
            want.remove('text');
            await db.compact();
            await _check(db, want);
            await db.close();
            db = await open(name, memory: true);
            await _check(db, want);
            if (state == 'clean') {
              db = await db.rekey(
                mode == 'none'
                    ? _modes['aes256']!
                    : const EncryptionConfig.none(),
              );
              await _check(db, want);
            }
            await db.close();
          });
        }

        test('$mode, archive', () async {
          final ReaxDB db = await ReaxDB.importFrom(
            archivePath: p.join(root.path, '$mode.rxdb'),
            path: p.join(root.path, 'restored'),
          );
          await _check(db, model());
          await db.close();
        });
      }
    });
  }
}

/// Every way to read [db] agrees with [want].
Future<void> _check(ReaxDB db, Map<String, Object?> want) async {
  final Map<String, Object?> read = <String, Object?>{};
  await for (final ReaxEntry<Object?> e in db.scan<Object?>()) {
    read[e.key] = e.value;
  }
  expect(read, want);
  for (final MapEntry<String, Object?> e in want.entries) {
    expect(await db.exists(e.key), isTrue, reason: e.key);
    expect(await db.get<Object?>(e.key), e.value, reason: e.key);
  }
  expect(db.listIndexes(), hasLength(2));
  final Iterable<Map<String, dynamic>> users = want.entries
      .where((MapEntry<String, Object?> e) => e.key.startsWith('users:'))
      .map((MapEntry<String, Object?> e) => e.value! as Map<String, dynamic>);
  for (int age = 0; age < 100; age += 3) {
    expect(
      await db.query('users').whereBetween('age', age, age + 2).count(),
      users.where((Map<String, dynamic> u) {
        final int a = u['age'] as int;
        return a >= age && a <= age + 2;
      }).length,
    );
  }
  for (final String city in <String>['Quito', 'Lima', 'New']) {
    final List<Map<String, dynamic>> found = await db
        .query('users')
        .whereEquals('city', city)
        .whereGreaterThan('age', 10)
        .find();
    expect(
      found,
      unorderedEquals(
        users.where(
          (Map<String, dynamic> u) =>
              u['city'] == city && (u['age'] as int) > 10,
        ),
      ),
    );
  }
}
