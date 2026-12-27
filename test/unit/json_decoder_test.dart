/// Values are parsed straight from their bytes. That has to give the same as
/// making a string first.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/src/core/util/value_codec.dart';
import 'package:test/test.dart';

void main() {
  test('parsing bytes gives what parsing a string gives', () {
    final Random random = Random(11);
    const List<int> runes = <int>[
      0x22, 0x5C, 0x2F, 0x08, 0x0A, 0x0D, 0x09, 0x00, 0x1F, 0x7F, 0x80, //
      0xE9, 0x7FF, 0x800, 0x2028, 0xFEFF, 0xFFFD, 0xFFFF, 0x10000, 0x1F600,
      0x10FFFF, 0x61, 0x62, 0x63, 0x20,
    ];
    String text() => String.fromCharCodes(<int>[
      for (int i = random.nextInt(12); i > 0; i--)
        if (random.nextInt(20) == 0)
          0xD800 +
              random.nextInt(0x800) // Half of a surrogate pair.
        else
          ...String.fromCharCode(runes[random.nextInt(runes.length)]).codeUnits,
    ]);
    Object? value(int depth) => switch (random.nextInt(depth == 0 ? 7 : 9)) {
      0 => null,
      1 => random.nextBool(),
      2 => random.nextInt(0x100000000) - 0x80000000,
      3 => (random.nextInt(1 << 20)) * 1000003 * (random.nextBool() ? 1 : -1),
      4 => (random.nextDouble() - 0.5) * pow(10, random.nextInt(600) - 300),
      5 => <num>[
        0,
        -0.0,
        1e21,
        -1e-7,
        5e-324,
        0.1,
        123456789012,
      ][random.nextInt(7)],
      6 => text(),
      7 => <Object?>[
        for (int i = random.nextInt(5); i > 0; i--) value(depth - 1),
      ],
      _ => <String, Object?>{
        for (int i = random.nextInt(5); i > 0; i--) text(): value(depth - 1),
      },
    };
    String show(Object? v) => switch (v) {
      final double d => 'double ${d.isNegative} $d',
      final int i => 'int $i',
      final String s => 'text ${s.codeUnits}',
      final List<dynamic> l => l.map(show).toString(),
      final Map<dynamic, dynamic> m =>
        m.entries
            .map(
              (MapEntry<dynamic, dynamic> e) => show(<Object?>[e.key, e.value]),
            )
            .toString(),
      _ => '$v',
    };
    for (int i = 0; i < 4000; i++) {
      final Map<String, Object?> document = <String, Object?>{
        for (int n = random.nextInt(6); n >= 0; n--) text(): value(3),
      };
      final Uint8List bytes = ValueCodec.encode(document);
      final Object? decoded = ValueCodec.decode(bytes);
      expect(decoded, isA<Map<String, dynamic>>());
      expect(
        show(decoded),
        show(jsonDecode(utf8.decode(Uint8List.sublistView(bytes, 1)))),
        reason: '$i',
      );
    }
  });

  test('damaged text is refused, as it was', () {
    final Uint8List good = ValueCodec.encode(<String, Object?>{'a': 'é😀'});
    for (int at = 1; at < good.length; at++) {
      for (final int byte in <int>[0x00, 0x22, 0x80, 0xC3, 0xF0, 0xFF]) {
        final Uint8List bad = Uint8List.fromList(good)..[at] = byte;
        Object? before;
        try {
          before = jsonDecode(utf8.decode(Uint8List.sublistView(bad, 1)));
        } on FormatException {
          expect(
            () => ValueCodec.decode(bad),
            throwsA(anything),
            reason: '$at $byte',
          );
          continue;
        }
        expect(ValueCodec.decode(bad), before, reason: '$at $byte');
      }
    }
  });
}
