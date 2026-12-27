/// Shared values must behave exactly like the deep copies they replace, and
/// never let a change through to the value they share.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/src/core/util/copy_on_write.dart';
import 'package:test/test.dart';

/// What `shareValue` stands in for.
Object? deepCopy(Object? value) => switch (value) {
  Uint8List() => Uint8List.fromList(value),
  Map<dynamic, dynamic>() => <String, dynamic>{
    for (final MapEntry<dynamic, dynamic> e in value.entries)
      e.key as String: deepCopy(e.value),
  },
  List<dynamic>() => <dynamic>[for (final Object? e in value) deepCopy(e)],
  _ => value,
};

Object? randomValue(Random random, [int depth = 0]) => switch (random.nextInt(
  depth > 2 ? 5 : 8,
)) {
  0 => null,
  1 => random.nextInt(100),
  2 => random.nextDouble(),
  3 => random.nextBool(),
  4 => 'text ${random.nextInt(9)}',
  5 => <dynamic>[
    for (int i = random.nextInt(4); i > 0; i--) randomValue(random, depth + 1),
  ],
  _ => randomMap(random, depth + 1),
};

Map<String, dynamic> randomMap(Random random, [int depth = 0]) =>
    <String, dynamic>{
      for (int i = random.nextInt(5); i > 0; i--)
        'k${random.nextInt(8)}': randomValue(random, depth),
    };

/// Does the same random thing to [a] and [b], and returns what each gave.
(Object?, Object?) act(Random random, Object? a, Object? b) {
  final int choice = random.nextInt(18);
  final int seed = random.nextInt(1 << 30);
  Object? run(Object? target) {
    final Random r = Random(seed);
    try {
      if (target is Map<String, dynamic>) return _onMap(target, choice, r);
      if (target is List<dynamic>) return _onList(target, choice, r);
      return target;
    } on RangeError {
      return 'RangeError';
    } on StateError {
      return 'StateError';
    }
  }

  return (run(a), run(b));
}

Object? _onMap(Map<String, dynamic> map, int choice, Random r) {
  final String key = 'k${r.nextInt(8)}';
  switch (choice) {
    case 0:
      map[key] = randomValue(r);
    case 1:
      return map.remove(key);
    case 2:
      return map.containsKey(key);
    case 3:
      return map.length;
    case 4:
      return map.keys.toList();
    case 5:
      return map.values.toList();
    case 6:
      return <Object?>[
        for (final MapEntry<String, dynamic> e in map.entries) ...<Object?>[
          e.key,
          e.value,
        ],
      ];
    case 7:
      map.addAll(randomMap(r));
    case 8:
      return map.putIfAbsent(key, () => randomValue(r));
    case 9:
      return map.update(key, (_) => 'updated', ifAbsent: () => 'absent');
    case 10:
      map.removeWhere((String k, dynamic v) => v is int);
    case 11:
      if (r.nextInt(4) == 0) map.clear();
    case 12:
      map.updateAll((String k, dynamic v) => v is int ? v + 1 : v);
    case 13:
      return map.toString();
    case 14:
      return jsonEncode(map);
    case 15:
      final List<Object?> seen = <Object?>[];
      map.forEach((String k, dynamic v) => seen.addAll(<Object?>[k, v]));
      return seen;
    case 16:
      return map.isEmpty || !map.isNotEmpty;
    case 17:
      return <String, dynamic>{...map};
  }
  return null;
}

Object? _onList(List<dynamic> list, int choice, Random r) {
  final int index = r.nextInt(5);
  switch (choice) {
    case 0:
      list.add(randomValue(r));
    case 1:
      return list.removeAt(index);
    case 2:
      list[index] = randomValue(r);
    case 3:
      return list.length;
    case 4:
      return list.toList();
    case 5:
      list.insert(index, randomValue(r));
    case 6:
      list.addAll(<dynamic>[1, 'b']);
    case 7:
      list.removeWhere((dynamic v) => v is int);
    case 8:
      return list.removeLast();
    case 9:
      return list.reversed.toList();
    case 10:
      list.sort((dynamic a, dynamic b) => '$a'.compareTo('$b'));
    case 11:
      if (r.nextInt(4) == 0) list.clear();
    case 12:
      list.length = min(index, list.length);
    case 13:
      return list.toString();
    case 14:
      return jsonEncode(list);
    case 15:
      return list.sublist(min(index, list.length));
    case 16:
      list.insertAll(min(index, list.length), <dynamic>['x', 'y']);
    case 17:
      return list.remove(list.isEmpty ? null : list.first);
  }
  return null;
}

/// Every map and list inside [value], itself included, in a fixed order.
List<Object?> containers(Object? value) => <Object?>[
  if (value is Map || (value is List && value is! Uint8List)) value,
  if (value is Map)
    for (final Object? inner in value.values) ...containers(inner),
  if (value is List && value is! Uint8List)
    for (final Object? inner in value) ...containers(inner),
];

void main() {
  test('behaves like a deep copy, whatever is done to it', () {
    for (int seed = 0; seed < 1500; seed++) {
      final Random random = Random(seed);
      final Map<String, dynamic> stored = randomMap(random);
      final String before = jsonEncode(stored);
      final Object? shared = shareValue(stored);
      final Object? copy = deepCopy(stored);
      for (int step = 0; step < 12; step++) {
        // Sometimes something inside, reached the same way in both.
        Object? a = shared;
        Object? b = copy;
        if (random.nextBool()) {
          final List<Object?> inside = containers(copy);
          final int which = random.nextInt(inside.length);
          a = containers(shared)[which];
          b = inside[which];
        }
        final (Object? fromShared, Object? fromCopy) = act(random, a, b);
        expect(fromShared, fromCopy, reason: 'seed $seed step $step');
        expect(shared, copy, reason: 'seed $seed step $step');
        expect(jsonEncode(shared), jsonEncode(copy), reason: 'seed $seed');
        expect(jsonEncode(stored), before, reason: 'seed $seed step $step');
      }
    }
  });

  test('two readers do not see the changes of each other', () {
    final Map<String, dynamic> stored = <String, dynamic>{
      'tags': <dynamic>['a'],
      'inner': <String, dynamic>{
        'list': <dynamic>[1],
      },
    };
    final Map<String, dynamic> one =
        shareValue(stored)! as Map<String, dynamic>;
    final Map<String, dynamic> two =
        shareValue(stored)! as Map<String, dynamic>;
    ((one['inner'] as Map<String, dynamic>)['list'] as List<dynamic>).add(2);
    (one['tags'] as List<dynamic>).clear();
    expect(two, stored);
    expect(stored['tags'], <String>['a']);
    expect(one, <String, dynamic>{
      'tags': <dynamic>[],
      'inner': <String, dynamic>{
        'list': <int>[1, 2],
      },
    });
  });

  test('the same value inside is the same object every time', () {
    final Map<String, dynamic> map =
        shareValue(<String, dynamic>{
              'list': <dynamic>[
                <String, dynamic>{'n': 1},
              ],
            })!
            as Map<String, dynamic>;
    final List<dynamic> list = map['list'] as List<dynamic>;
    expect(identical(map['list'], list), isTrue);
    expect(identical(map.values.first, list), isTrue);
    expect(identical(map.entries.first.value, list), isTrue);
    expect(identical(list.first, list[0]), isTrue);
  });

  test('keys, values and entries show what changes later', () {
    final Map<String, dynamic> map =
        shareValue(<String, dynamic>{'a': 1, 'b': 2})! as Map<String, dynamic>;
    final Iterable<String> keys = map.keys;
    final Iterable<dynamic> values = map.values;
    final Iterable<MapEntry<String, dynamic>> entries = map.entries;
    map['c'] = 3;
    map.remove('a');
    expect(keys, <String>['b', 'c']);
    expect(values, <int>[2, 3]);
    expect(entries.map((MapEntry<String, dynamic> e) => e.key), <String>[
      'b',
      'c',
    ]);
    map.clear();
    expect(keys, isEmpty);
    expect(values.length, 0);
  });

  test('bytes are copied', () {
    final Uint8List stored = Uint8List.fromList(<int>[1, 2]);
    final Uint8List shared = shareValue(stored)! as Uint8List;
    shared[0] = 9;
    expect(stored, <int>[1, 2]);
  });
}
