/// Writes the databases of one compatibility fixture.
///
/// Run by `make_fixtures.dart` inside a package that depends on the released
/// version in question, so it may only use the API of 2.0.0.
///
///     dart run fixture_writer.dart <directory>
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';

Map<String, EncryptionConfig> _modes() => <String, EncryptionConfig>{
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

Future<void> main(List<String> args) async {
  final String root = args.single;
  final Map<String, Object?> expected = <String, Object?>{};
  for (final MapEntry<String, EncryptionConfig> mode in _modes().entries) {
    final Random random = Random(7);
    final Map<String, Object?> model = <String, Object?>{};
    final String path = '$root/${mode.key}-clean';
    // Small enough that the data ends up in several tables and in the log.
    Future<ReaxDB> open() => ReaxDB.open(
      path: path,
      encryption: mode.value,
      syncMode: SyncMode.os,
      memtableSizeBytes: 3000,
      logOutputs: <LogOutput>[],
    );

    Map<String, dynamic> user(int i) => <String, dynamic>{
      'name': 'Usuario ñ $i',
      'age': random.nextInt(40),
      'city': <String?>['Quito', 'Lima', null][random.nextInt(3)],
      'score': random.nextInt(100) / 4,
      'tags': <Object?>['a', 1, null, true],
      'nested': <String, dynamic>{'big': 9007199254740993, 'neg': -i},
    };

    ReaxDB db = await open();
    await db.createIndex('users', <String>['age']);
    await db.createIndex('users', <String>['city', 'age']);
    for (int round = 0; round < 3; round++) {
      for (int i = 0; i < 25; i++) {
        final String id = 'users:${random.nextInt(40)}';
        if (random.nextInt(4) == 0) {
          await db.delete(id);
          model.remove(id);
        } else {
          final Map<String, dynamic> value = user(i);
          await db.put(id, value);
          model[id] = value;
        }
      }
      final Map<String, Object?> plain = <String, Object?>{
        'text': 'línea\n😀 $round',
        'empty': '',
        'int': -round,
        'double': round + 0.5,
        'bool': round.isEven,
        'null': null,
        'bytes-$round': Uint8List.fromList(<int>[0, 1, 255, round]),
        'long-$round': 'x' * 700,
      };
      await db.putBatch(plain);
      model.addAll(plain);
      await db.transaction((ReaxTransaction tx) async {
        await tx.put('tx-a', round);
        await tx.put('users:tx', <String, dynamic>{'age': 99, 'city': 'Lima'});
      });
      model['tx-a'] = round;
      model['users:tx'] = <String, dynamic>{'age': 99, 'city': 'Lima'};
      await db.put('later', 'kept', expiresAt: DateTime.utc(2100));
      model['later'] = 'kept';
      await db.put('past', 'gone', expiresAt: DateTime.utc(2000));
      if (round < 2) {
        await db.close();
        db = await open();
      }
    }
    await db.exportTo('$root/${mode.key}.rxdb');
    // The files of a live database: what a killed process leaves.
    _copy(Directory(path), Directory('$root/${mode.key}-crash'));
    await db.close();
    expected[mode.key] = <String, Object?>{
      for (final MapEntry<String, Object?> e in model.entries)
        e.key: e.value is Uint8List
            ? <String, Object?>{'bytes': e.value}
            : <String, Object?>{'value': e.value},
    };
  }
  File('$root/expected.json').writeAsStringSync(jsonEncode(expected));
}

void _copy(Directory from, Directory to) {
  to.createSync(recursive: true);
  for (final FileSystemEntity entity in from.listSync()) {
    final String target =
        '${to.path}/${entity.uri.pathSegments.lastWhere((String s) => s.isNotEmpty)}';
    if (entity is Directory) _copy(entity, Directory(target));
    if (entity is File) entity.copySync(target);
  }
}
