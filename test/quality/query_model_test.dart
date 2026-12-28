/// Random documents, indexes and queries, checked against a plain map and a
/// second, independent implementation of the query conditions.
///
/// The values are chosen to be awkward: -0.0, integers past 2^53, strings
/// with a NUL or outside the BMP, nested lists and maps, missing fields.
///
/// Every run uses the same seeds. To search further:
///
///     REAXDB_SEED=5000 REAXDB_RUNS=200 dart test test/quality/query_model_test.dart
library;

import 'dart:convert';
import 'dart:math';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:test/test.dart';

import '../support/io.dart';

typedef _Json = Map<String, dynamic>;
typedef _Condition = (String field, QueryOperator operator, Object? value);

/// Conditions that must all hold, and lists of filters of which one must.
typedef _Filter = ({List<_Condition> all, List<List<Object>> anyOf});

int _env(String name, int fallback) =>
    int.tryParse(Platform.environment[name] ?? '') ?? fallback;

void main() {
  final int first = _env('REAXDB_SEED', 1);
  final int runs = _env('REAXDB_RUNS', 16);
  for (int seed = first; seed < first + runs; seed++) {
    test('seed $seed', () async {
      final Directory root = Directory.systemTemp.createTempSync('reaxdb_q_');
      try {
        await _Run(seed, root).execute();
      } finally {
        await ReaxDB.closeAll();
        root.deleteSync(recursive: true);
      }
    }, timeout: const Timeout(Duration(minutes: 6)));
  }
}

// ---------------------------------------------------------------------------
// The conditions, written again from the documentation.

int _rank(Object? v) => switch (v) {
  null => 0,
  false => 1,
  true => 2,
  num() => 3,
  String() => 4,
  List<Object?>() => 5,
  _ => 6,
};

int _compareBytes(List<int> a, List<int> b) {
  for (int i = 0; i < min(a.length, b.length); i++) {
    if (a[i] != b[i]) return a[i] - b[i];
  }
  return a.length - b.length;
}

int _compareNumbers(num a, num b) {
  // `==` first: in JavaScript -0.0 is an int, before 0.
  if (a is int && b is int) return a == b ? 0 : a.compareTo(b);
  bool isWhole(num n) => n.abs() < 1e18 && n == n.truncateToDouble();
  if (isWhole(a) && isWhole(b)) return a.toInt().compareTo(b.toInt());
  final double x = a.toDouble();
  final double y = b.toDouble();
  return x < y ? -1 : (x > y ? 1 : 0);
}

int _compare(Object? a, Object? b) {
  final int byRank = _rank(a) - _rank(b);
  if (byRank != 0) return byRank;
  if (a is num && b is num) return _compareNumbers(a, b);
  if (a is String && b is String) {
    return a == b ? 0 : _compareBytes(utf8.encode(a), utf8.encode(b));
  }
  if (a is List<Object?> && b is List<Object?>) {
    for (int i = 0; i < min(a.length, b.length); i++) {
      final int c = _compare(a[i], b[i]);
      if (c != 0) return c;
    }
    return a.length - b.length;
  }
  if (a is Map && b is Map) {
    List<Object?> flat(Map<dynamic, dynamic> map) => <Object?>[
      for (final String key
          in map.keys.cast<String>().toList()
            ..sort()) ...<Object?>[key, map[key]],
    ];
    return _compare(flat(a), flat(b));
  }
  return 0;
}

Object? _field(_Json document, String path) {
  Object? value = document;
  for (final String segment in path.split('.')) {
    if (value is! Map) return null;
    value = value[segment];
  }
  return value;
}

bool _matches(_Json document, _Condition condition) {
  final (String field, QueryOperator operator, Object? wanted) = condition;
  final Object? value = _field(document, field);
  switch (operator) {
    case QueryOperator.equals:
      return _compare(value, wanted) == 0;
    case QueryOperator.notEquals:
      return _compare(value, wanted) != 0;
    case QueryOperator.greaterThan:
      return _compare(value, wanted) > 0;
    case QueryOperator.greaterThanOrEqual:
      return _compare(value, wanted) >= 0;
    case QueryOperator.lessThan:
      return _compare(value, wanted) < 0;
    case QueryOperator.lessThanOrEqual:
      return _compare(value, wanted) <= 0;
    case QueryOperator.between:
      final List<Object?> range = wanted! as List<Object?>;
      return _compare(value, range[0]) >= 0 && _compare(value, range[1]) <= 0;
    case QueryOperator.inList:
      return (wanted! as List<Object?>).any(
        (Object? e) => _compare(e, value) == 0,
      );
    case QueryOperator.contains:
      if (value is String && wanted is String) return value.contains(wanted);
      return value is List<Object?> &&
          value.any((Object? e) => _compare(e, wanted) == 0);
  }
}

bool _satisfies(_Json document, _Filter filter) =>
    filter.all.every((_Condition c) => _matches(document, c)) &&
    filter.anyOf.every(
      (List<Object> alternatives) => alternatives.any(
        (Object one) => _satisfies(document, one as _Filter),
      ),
    );

void _apply(QueryBuilder builder, _Filter filter) {
  for (final _Condition c in filter.all) {
    builder.where(c.$1, c.$2, c.$3);
  }
  for (final List<Object> alternatives in filter.anyOf) {
    builder.whereAny(<void Function(QueryBuilder)>[
      for (final Object one in alternatives)
        (QueryBuilder q) => _apply(q, one as _Filter),
    ]);
  }
}

String _describe(_Filter filter) => <String>[
  for (final _Condition c in filter.all)
    '${c.$1} ${c.$2.name} ${jsonEncode(c.$3)}',
  for (final List<Object> alternatives in filter.anyOf)
    'any of ${<String>[for (final Object f in alternatives) _describe(f as _Filter)]}',
].join(' and ');

_Json _copy(Object? value) => jsonDecode(jsonEncode(value)) as _Json;

// ---------------------------------------------------------------------------

class _Run {
  _Run(int seed, this._root)
    : _random = Random(seed),
      _inMemory = seed.isOdd,
      _background = seed % 4 == 2;

  static const List<String> _fields = <String>['x', 'y', 'n.a', 'n.b.c'];
  static const int _p53 = 9007199254740992;

  final Directory _root;
  final Random _random;
  final bool _inMemory;
  final bool _background;

  late ReaxDB _db;
  final Map<String, _Json> _model = <String, _Json>{};
  final List<List<String>> _indexes = <List<String>>[];

  T _pick<T>(List<T> from) => from[_random.nextInt(from.length)];

  Object? _value() => switch (_random.nextInt(14)) {
    0 => null,
    1 => _random.nextBool(),
    2 || 3 => _random.nextInt(5) - 2,
    4 => (_random.nextInt(5) - 2) / 2,
    5 => (_random.nextInt(5) - 2).toDouble(),
    6 => _pick(<double>[-0.0, 1e308, -1e308, 5e-324]),
    7 => _pick(<int>[1, -1]) * (_p53 + _random.nextInt(4) - 1),
    8 || 9 || 10 => _pick(<String>[
      '',
      'a',
      'a\u0000',
      'a\u0000b',
      'ab',
      '\u0000',
      'é',
      '\u{1F600}',
      '\uFFFD',
      '\uE000',
      '1',
    ]),
    11 || 12 => _pick(<List<Object?>>[
      <Object?>[],
      <Object?>[1],
      <Object?>[1.0, 'a'],
      <Object?>['a'],
      <Object?>['a\u0000'],
      <Object?>[null],
      <Object?>[<Object?>[]],
      <Object?>[1, 2, 3],
    ]),
    _ => _pick(<Map<String, Object?>>[
      <String, Object?>{},
      <String, Object?>{'k': 1},
      <String, Object?>{'k': 1.0, 'a': null},
      <String, Object?>{
        'k': <String, Object?>{'k': 'a'},
      },
    ]),
  };

  _Json _document() => <String, dynamic>{
    if (_random.nextInt(5) > 0) 'x': _value(),
    if (_random.nextInt(5) > 0) 'y': _value(),
    'n': _random.nextInt(6) == 0
        ? _value()
        : <String, dynamic>{
            if (_random.nextInt(4) > 0) 'a': _value(),
            'b': _random.nextInt(4) == 0
                ? _value()
                : <String, dynamic>{'c': _value()},
          },
  };

  static const List<String> _idHeads = <String>[
    '1',
    '10',
    '2',
    'é',
    'a:b',
    'z\u0000',
    '\u{1F600}',
    '\uFFFF',
  ];

  String _id() => '${_pick(_idHeads)}${_random.nextInt(12)}';

  _Condition _condition() {
    final QueryOperator operator = _pick(QueryOperator.values);
    return (
      _pick(_fields),
      operator,
      switch (operator) {
        QueryOperator.between => <Object?>[_value(), _value()],
        QueryOperator.inList => <Object?>[
          for (int i = _random.nextInt(5); i > 0; i--) _value(),
        ],
        _ => _value(),
      },
    );
  }

  _Filter _filter(int most, int depth) => (
    all: <_Condition>[
      for (int i = _random.nextInt(most + 1); i > 0; i--) _condition(),
    ],
    anyOf: <List<Object>>[
      if (depth > 0 && _random.nextInt(5) < 2)
        for (int i = 1 + _random.nextInt(2); i > 0; i--)
          <Object>[
            for (
              int j = _random.nextInt(8) == 0 ? 0 : 1 + _random.nextInt(3);
              j > 0;
              j--
            )
              _filter(2, depth - 1),
          ],
    ],
  );

  Future<ReaxDB> _open() => ReaxDB.open(
    path: '${_root.path}/db',
    keepInMemory: _inMemory,
    background: _background,
    syncMode: SyncMode.none,
    memtableSizeBytes: 1 << 16,
  );

  Future<void> execute() async {
    _db = await _open();
    for (int step = 0; step < 90; step++) {
      await _change();
      for (int i = 0; i < 4; i++) {
        await _query(step);
      }
    }
    await _db.close();
  }

  Future<void> _change() async {
    final String id = _id();
    switch (_random.nextInt(14)) {
      case 0:
        final List<String> fields = (<String>[
          ..._fields,
        ]..shuffle(_random)).sublist(0, 1 + _random.nextInt(3));
        if (_indexes.any((List<String> e) => e.join('|') == fields.join('|'))) {
          return;
        }
        await _db.createIndex('c', fields);
        _indexes.add(fields);
      case 1:
        if (_indexes.isEmpty) return;
        await _db.dropIndex(
          'c',
          _indexes.removeAt(_random.nextInt(_indexes.length)),
        );
      case 2:
        await _db.close();
        _db = await _open();
      case 3:
        await _db.flush();
      case 4:
        await _db.compact();
      case 5:
        final Map<String, _Json> batch = <String, _Json>{
          for (int i = 0; i < 20; i++) _id(): _document(),
        };
        await _db.putBatch(<String, Object?>{
          for (final MapEntry<String, _Json> e in batch.entries)
            'c:${e.key}': e.value,
        });
        batch.forEach((String id, _Json d) => _model[id] = _copy(d));
      case 6:
        final Map<String, _Json?> changes = <String, _Json?>{
          for (int i = 0; i < 5; i++)
            _id(): _random.nextBool() ? _document() : null,
        };
        await _db.transaction((ReaxTransaction tx) async {
          for (final MapEntry<String, _Json?> e in changes.entries) {
            await (e.value == null
                ? tx.delete('c:${e.key}')
                : tx.put('c:${e.key}', e.value));
          }
        });
        changes.forEach((String id, _Json? d) {
          if (d == null) {
            _model.remove(id);
          } else {
            _model[id] = _copy(d);
          }
        });
      case 7:
        await _db.delete('c:$id');
        _model.remove(id);
      case 8:
        await _db.put('c:$id', 'not a document');
        _model.remove(id);
      case 9:
        await _db.put('c:$id', _document(), expiresAt: DateTime.utc(2001));
        _model.remove(id);
      case 10:
        final _Condition c = ('x', QueryOperator.equals, _value());
        final Object? y = _value();
        final int updated = await _db.query('c').where(c.$1, c.$2, c.$3).update(
          <String, dynamic>{'y': y},
        );
        int expected = 0;
        for (final _Json d in _model.values) {
          if (!_matches(d, c)) continue;
          expected++;
          d['y'] = jsonDecode(jsonEncode(y));
        }
        expect(updated, expected, reason: 'updated');
      case 11:
        final _Condition c = ('y', QueryOperator.equals, _value());
        await _db.query('c').where(c.$1, c.$2, c.$3).delete();
        _model.removeWhere((_, _Json d) => _matches(d, c));
      case 12:
        await _db.put('c2:$id', _document());
      default:
        final _Json document = _document();
        await _db.put(
          'c:$id',
          document,
          expiresAt: _random.nextBool() ? DateTime.utc(2099) : null,
        );
        _model[id] = _copy(document);
    }
  }

  Future<void> _query(int step) async {
    final _Filter filter = _filter(3, 2);
    final bool unconditional = filter.all.isEmpty && filter.anyOf.isEmpty;
    QueryBuilder query() {
      final QueryBuilder builder = _db.query('c');
      _apply(builder, filter);
      return builder;
    }

    final String about =
        'step $step, indexes $_indexes, conditions ${_describe(filter)}';
    List<String> texts(Iterable<_Json> documents) =>
        documents.map(jsonEncode).toList()..sort();

    final List<_Json> matching = <_Json>[
      for (final _Json d in _model.values)
        if (_satisfies(d, filter)) d,
    ];
    final List<String> all = texts(matching);
    expect(texts(await query().find()), all, reason: about);
    // Without conditions `count` counts the entries of the collection, and
    // some of them are not documents.
    if (!unconditional) {
      expect(await query().count(), all.length, reason: 'count, $about');
    }

    final int limit = _random.nextInt(8);
    final List<String> some = texts(await query().limit(limit).find());
    expect(some, hasLength(min(limit, all.length)), reason: 'limit, $about');
    final List<String> left = <String>[...all];
    for (final String document in some) {
      expect(left.remove(document), isTrue, reason: 'limit, $about');
    }
    expect(
      await query().findOne() == null,
      all.isEmpty,
      reason: 'findOne, $about',
    );

    // Documents that tie may come in any order: compare what they are
    // sorted by.
    final String by = _pick(_fields);
    final bool descending = _random.nextBool();
    final bool nullsLast = _random.nextBool();
    final int offset = _random.nextInt(4);
    int order(Object? a, Object? b) {
      if (a == null || b == null) {
        if (a == null && b == null) return 0;
        return (a == null) == nullsLast ? 1 : -1;
      }
      return descending ? -_compare(a, b) : _compare(a, b);
    }

    final List<Object?> sorted = <Object?>[
      for (final _Json d in matching) _field(d, by),
    ]..sort(order);
    final List<Object?> want = sorted.skip(offset).take(limit).toList();
    final List<Object?> got = <Object?>[
      for (final _Json d
          in await query()
              .orderBy(by, descending: descending, nullsLast: nullsLast)
              .offset(offset)
              .limit(limit)
              .find())
        _field(d, by),
    ];
    final String how = 'ordered by $by, $about';
    expect(got, hasLength(want.length), reason: how);
    for (int i = 0; i < got.length; i++) {
      expect(order(got[i], want[i]), 0, reason: 'at $i, $how');
    }
  }
}
