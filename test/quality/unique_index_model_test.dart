/// Random writes against unique indexes, checked against a plain map: a
/// write is refused exactly when it would leave two equal documents, and
/// then nothing of it is stored.
///
///     REAXDB_SEED=5000 REAXDB_RUNS=200 dart test test/quality/unique_index_model_test.dart
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';

typedef _Json = Map<String, dynamic>;

int _env(String name, int fallback) =>
    int.tryParse(Platform.environment[name] ?? '') ?? fallback;

void main() {
  final int first = _env('REAXDB_SEED', 1);
  final int runs = _env('REAXDB_RUNS', 16);
  for (int seed = first; seed < first + runs; seed++) {
    test('seed $seed', () async {
      final Directory root = Directory.systemTemp.createTempSync('reaxdb_u_');
      try {
        await _Run(seed, root).execute();
      } finally {
        await ReaxDB.closeAll();
        root.deleteSync(recursive: true);
      }
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}

class _Run {
  _Run(int seed, this._root)
    : _random = Random(seed),
      _inMemory = seed.isOdd,
      _background = seed % 4 == 2,
      _encrypted = seed % 3 == 0;

  final Directory _root;
  final Random _random;
  final bool _inMemory;
  final bool _background;
  final bool _encrypted;

  late ReaxDB _db;
  Map<String, _Json> _model = <String, _Json>{};
  final Map<String, List<String>> _unique = <String, List<String>>{};
  int refused = 0;

  static final int _big = int.parse('9007199254740992');

  Object? _value() => switch (_random.nextInt(12)) {
    0 => null,
    1 => -0.0,
    2 => _random.nextInt(4).toDouble(),
    3 => _big + (_random.nextInt(3) * 2),
    4 => 'a\u0000',
    5 => <Object?>[_random.nextInt(2), null],
    6 => 'a',
    _ => _random.nextInt(30),
  };

  _Json _document() => <String, dynamic>{
    if (_random.nextInt(6) > 0) 'x': _value(),
    'n': <String, dynamic>{'y': _value()},
  };

  String _id() => '${_random.nextInt(25)}';

  /// The values of [document] in [fields], or null when one is missing.
  static String? _values(_Json document, List<String> fields) {
    final List<Object?> values = <Object?>[
      for (final String field in fields)
        field == 'x' ? document['x'] : (document['n'] as _Json)['y'],
    ];
    if (values.contains(null)) return null;
    Object? plain(Object? v) => v is double && v == v.truncateToDouble()
        ? v.toInt()
        : v is List<Object?>
        ? <Object?>[for (final Object? e in v) plain(e)]
        : v;
    return jsonEncode(plain(values));
  }

  static bool _isUnique(Map<String, _Json> documents, List<String> fields) {
    final Set<String> seen = <String>{};
    return documents.values.every((_Json d) {
      final String? values = _values(d, fields);
      return values == null || seen.add(values);
    });
  }

  Future<ReaxDB> _open() => ReaxDB.open(
    path: '${_root.path}/db',
    keepInMemory: _inMemory,
    background: _background,
    syncMode: SyncMode.none,
    memtableSizeBytes: 1 << 14,
    encryption: _encrypted
        ? EncryptionConfig.aes256(key: _key)
        : const EncryptionConfig.none(),
  );

  static final Uint8List _key = Uint8List.fromList(List<int>.filled(32, 7));

  /// Does [write], which leaves [after], or is refused.
  Future<void> _attempt(
    Map<String, _Json> after,
    Future<void> Function() write,
    String about,
  ) async {
    final bool allowed = _unique.values.every(
      (List<String> fields) => _isUnique(after, fields),
    );
    if (allowed) {
      await write();
      _model = after;
      return;
    }
    refused++;
    UniqueConstraintException? error;
    try {
      await write();
    } on UniqueConstraintException catch (e) {
      error = e;
    }
    expect(error, isNotNull, reason: '$about should be refused');
    expect(error!.collection, 'c');
    expect(_unique.values, contains(equals(error.fields)));
    expect(error.id, isNot(error.existingId));
  }

  Map<String, _Json> _with(Map<String, _Json?> changes) {
    final Map<String, _Json> after = <String, _Json>{..._model};
    changes.forEach((String id, _Json? d) {
      if (d == null) {
        after.remove(id);
      } else {
        after[id] = d;
      }
    });
    return after;
  }

  Future<void> execute() async {
    _db = await _open();
    // While it is empty: later it seldom has no equal documents.
    final List<String> fields = <List<String>>[
      <String>['x'],
      <String>['n.y'],
      <String>['x', 'n.y'],
    ][_random.nextInt(3)];
    await _db.createIndex('c', fields, unique: true);
    _unique['c.${fields.join('+')}'] = fields;
    for (int step = 0; step < 220 || refused == 0; step++) {
      await _change(step);
      if (step % 10 == 9) await _verify(step);
    }
    await _verify(220);
    expect(refused, isNonZero, reason: 'the test tests something');
    await _db.close();
  }

  Future<void> _verify(int step) async {
    final Map<String, String> stored = <String, String>{};
    await for (final ReaxEntry<Object?> e in _db.scanPrefix<Object?>('c:')) {
      stored[e.key.substring(2)] = jsonEncode(e.value);
    }
    expect(stored, <String, String>{
      for (final MapEntry<String, _Json> e in _model.entries)
        e.key: jsonEncode(e.value),
    }, reason: 'step $step');
    final Object? x = _value();
    expect(
      await _db.query('c').whereEquals('x', x).count(),
      _model.values.where((_Json d) => valuesEqual(d['x'], x)).length,
    );
    expect(
      <String, bool>{
        for (final IndexDefinition d in _db.listIndexes('c')) d.name: d.unique,
      },
      <String, bool>{for (final String name in _unique.keys) name: true},
    );
  }

  Future<void> _change(int step) async {
    final String id = _id();
    switch (_random.nextInt(16)) {
      case 0:
        final List<String> fields = <List<String>>[
          <String>['x'],
          <String>['n.y'],
          <String>['x', 'n.y'],
        ][_random.nextInt(3)];
        final String name = 'c.${fields.join('+')}';
        if (_unique.containsKey(name)) return;
        if (_isUnique(_model, fields)) {
          await _db.createIndex('c', fields, unique: true);
          _unique[name] = fields;
          return;
        }
        await expectLater(
          _db.createIndex('c', fields, unique: true),
          throwsA(isA<UniqueConstraintException>()),
          reason: 'step $step, $fields',
        );
      case 1:
        if (_unique.isEmpty || _random.nextInt(12) > 0) return;
        // What it held is still unique, so it can be created again.
        final List<String> dropped = _unique.values.first;
        await _db.dropIndex('c', dropped);
        await _db.createIndex('c', dropped, unique: true);
      case 2:
        await _db.close();
        _db = await _open();
      case 3:
        await _db.flush();
      case 4:
        await _db.compact();
      case 5 || 6:
        final Map<String, _Json?> batch = <String, _Json?>{
          for (int i = 0; i < 2 + _random.nextInt(3); i++) _id(): _document(),
        };
        await _attempt(
          _with(batch),
          () => _db.putBatch(<String, Object?>{
            for (final MapEntry<String, _Json?> e in batch.entries)
              'c:${e.key}': e.value,
          }),
          'step $step, batch $batch',
        );
      case 7 || 8:
        final Map<String, _Json?> changes = <String, _Json?>{
          for (int i = 0; i < 3; i++)
            _id(): _random.nextInt(3) > 0 ? _document() : null,
        };
        await _attempt(
          _with(changes),
          () => _db.transaction((ReaxTransaction tx) async {
            for (final MapEntry<String, _Json?> e in changes.entries) {
              await (e.value == null
                  ? tx.delete('c:${e.key}')
                  : tx.put('c:${e.key}', e.value));
            }
          }),
          'step $step, transaction $changes',
        );
      case 9:
        // Two documents swap what they hold.
        final List<String> ids = _model.keys.toList()..shuffle(_random);
        if (ids.length < 2) return;
        final Map<String, _Json?> swap = <String, _Json?>{
          ids[0]: _model[ids[1]],
          ids[1]: _model[ids[0]],
        };
        await _attempt(
          _with(swap),
          () => _db.putBatch(<String, Object?>{
            for (final MapEntry<String, _Json?> e in swap.entries)
              'c:${e.key}': e.value,
          }),
          'step $step, swap',
        );
      case 10:
        await _db.delete('c:$id');
        _model.remove(id);
      case 11:
        // Expired from the start: it holds nothing.
        await _db.put('c:$id', _document(), expiresAt: DateTime.utc(2001));
        _model.remove(id);
      case 12:
        final Object? value = _value();
        final Map<String, _Json> after = <String, _Json>{
          for (final MapEntry<String, _Json> e in _model.entries)
            e.key: valuesEqual(e.value['x'], 5)
                ? <String, dynamic>{...e.value, 'x': value}
                : e.value,
        };
        await _attempt(
          after,
          () => _db.query('c').whereEquals('x', 5).update(<String, dynamic>{
            'x': value,
          }),
          'step $step, update to $value',
        );
      default:
        final _Json document = _document();
        await _attempt(
          _with(<String, _Json?>{id: document}),
          () => _db.put('c:$id', document),
          'step $step, put $id $document',
        );
    }
  }
}
