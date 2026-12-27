/// The faster encoders write exactly what the ones they replace did.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/util/byte_writer.dart';
import 'package:reaxdb_dart/src/core/util/json_writer.dart';
import 'package:reaxdb_dart/src/core/util/record_codec.dart';
import 'package:reaxdb_dart/src/core/util/value_codec.dart';
import 'package:reaxdb_dart/src/core/util/varint.dart';
import 'package:test/test.dart';

final class _WithToJson {
  Map<String, Object?> toJson() => <String, Object?>{'made': true};
}

final class _Broken {}

/// A checksum computed bit by bit, straight from the definition.
int _referenceCrc(List<int> bytes) {
  int crc = 0xFFFFFFFF;
  for (final int byte in bytes) {
    crc ^= byte;
    for (int bit = 0; bit < 8; bit++) {
      crc = (crc & 1) != 0 ? 0xEDB88320 ^ (crc >> 1) : crc >> 1;
    }
  }
  return (crc ^ 0xFFFFFFFF) & 0xFFFFFFFF;
}

void main() {
  List<int>? written(Object? value) {
    final ByteWriter out = ByteWriter(1);
    return writeJson(out, value) ? out.toBytes() : null;
  }

  group('writeJson', () {
    void same(Object? value, {String? reason}) =>
        expect(written(value), utf8.encode(jsonEncode(value)), reason: reason);

    test('every UTF-16 unit, alone and between others', () {
      for (int from = 0; from < 0x10000; from += 256) {
        final List<String> alone = <String>[
          for (int unit = from; unit < from + 256; unit++)
            String.fromCharCode(unit),
        ];
        same(alone, reason: 'units from $from');
        same(alone.map((String s) => 'a${s}b').toList(), reason: '$from');
        // The units of one string, in a row: pairs, and halves of pairs.
        same(alone.join(), reason: 'joined from $from');
      }
    });

    test('random text of any length, with pairs across the blocks', () {
      final Random random = Random(7);
      const List<int> units = <int>[
        0x41, 0x22, 0x5C, 0x0A, 0x01, 0x7F, 0xE9, 0x20AC, //
        0xD83D, 0xDE00, 0xFFFD, 0xFEFF,
      ];
      for (int i = 0; i < 400; i++) {
        same(
          String.fromCharCodes(<int>[
            for (int n = random.nextInt(i.isEven ? 40 : 3000); n > 0; n--)
              units[random.nextInt(units.length)],
          ]),
        );
      }
      for (int before = 1020; before < 1028; before++) {
        same('${'x' * before}\u{1F600}y');
        same('${'x' * before}\uD83D');
      }
    });

    test('numbers', () {
      final Random random = Random(3);
      final List<num> numbers = <num>[
        0, -0.0, 1, -1, 9, 10, 99, 100, 1.5, -2.25, 1e21, 1e300, 5e-324, //
        999999999999999, 1000000000000000, 9007199254740992, -9007199254740992,
        1.0, 100.0, 1e20,
      ];
      for (int i = 0; i < 5000; i++) {
        numbers
          ..add(random.nextInt(1 << 31) >> random.nextInt(31))
          ..add(-random.nextInt(1 << 31))
          ..add((random.nextDouble() - 0.5) * pow(10, random.nextInt(40) - 20));
      }
      for (final num number in numbers) {
        same(number, reason: '$number');
      }
      same(numbers);
    });

    test('structures', () {
      same(<String, Object?>{});
      same(<Object?>[]);
      same(<String, Object?>{
        'a': <Object?>[1, null, true, false, <Object?>[]],
        'ключ "x"': <String, Object?>{'': ''},
        'bytes': Uint8List.fromList(<int>[1, 2]),
      });
      same(<dynamic, dynamic>{
        'typed': <int>[1],
      });
    });

    test('leaves what it does not know to jsonEncode', () {
      expect(written(double.nan), isNull);
      expect(written(<Object?>[double.infinity]), isNull);
      expect(written(<Object?>[double.negativeInfinity]), isNull);
      expect(written(<int, int>{1: 1}), isNull);
      expect(written(<Object?>[_WithToJson()]), isNull);
      final List<Object?> itself = <Object?>[];
      itself.add(itself);
      expect(written(itself), isNull);
    });
  });

  group('records', () {
    final DateTime expiry = DateTime.fromMillisecondsSinceEpoch(1900000000123);

    test('are the header, the tag and the JSON', () {
      for (final Object value in <Object>[
        <String, Object?>{'a': 1, 'b': 'é'},
        <Object?>['a', 1],
        <Object?>[_WithToJson()],
      ]) {
        final List<int> json = utf8.encode(jsonEncode(value));
        expect(RecordEnvelope.encode(value), <int>[1, 0, 7, ...json]);
        final Uint8List expiring = RecordEnvelope.encode(
          value,
          expiresAt: expiry,
        );
        expect(expiring.sublist(0, 2), <int>[1, 1]);
        expect(expiring.sublist(10), <int>[7, ...json]);
        expect(RecordEnvelope.peekExpiry(expiring), expiry);
      }
    });

    test('a value that cannot be stored spoils nothing for the next one', () {
      for (final Object bad in <Object>[
        <String, Object?>{'long': 'x' * 5000, 'bad': _Broken()},
        <Object?>[double.nan],
        <Object?, Object?>{1: 2},
      ]) {
        expect(
          () => RecordEnvelope.encode(bad),
          throwsA(isA<SerializationException>()),
        );
        expect(
          RecordEnvelope.decode(
            RecordEnvelope.encode(<String, Object?>{'ok': true}),
          ).value,
          <String, Object?>{'ok': true},
        );
      }
    });

    test('a value encoded while another one is does not mix with it', () {
      final Object? inner = RecordEnvelope.decode(
        RecordEnvelope.encode(<String, Object?>{'outer': _Nested()}),
      ).value;
      expect(inner, <String, Object?>{
        'outer': <String, Object?>{'length': _Nested().toJson()['length']},
      });
    });

    test('later records do not change earlier ones', () {
      final Uint8List first = RecordEnvelope.encode(<String, Object?>{'a': 1});
      final List<int> copy = first.toList();
      RecordEnvelope.encode(<String, Object?>{'b': 'something else'});
      expect(first, copy);
    });
  });

  test('checksums of any length, whole or in part', () {
    expect(Crc32.compute(utf8.encode('123456789')), 0xCBF43926);
    final Random random = Random(11);
    for (int length = 0; length < 200; length++) {
      final Uint8List bytes = Uint8List.fromList(<int>[
        for (int i = 0; i < length; i++) random.nextInt(256),
      ]);
      expect(Crc32.compute(bytes), _referenceCrc(bytes), reason: '$length');
      final int start = length == 0 ? 0 : random.nextInt(length);
      final int end = start + random.nextInt(length - start + 1);
      expect(
        Crc32.compute(bytes, start, end),
        _referenceCrc(bytes.sublist(start, end)),
        reason: '$start to $end of $length',
      );
    }
  });

  test('a frame written in place is the frame written in pieces', () {
    final Random random = Random(5);
    for (final int length in <int>[0, 1, 127, 128, 300, 20000]) {
      final Uint8List payload = Uint8List.fromList(<int>[
        for (int i = 0; i < length; i++) random.nextInt(256),
      ]);
      final ByteWriter out = ByteWriter(1)..addByte(9);
      RecordCodec.writeFrame(out, length, (ByteWriter w) => w.add(payload));
      expect(out.toBytes(), <int>[9, ...RecordCodec.encodeRecord(payload)]);
    }
  });

  test('varints are those of Varint', () {
    for (final int value in <int>[0, 1, 127, 128, 16383, 16384, 0x7FFFFFFF]) {
      final ByteWriter out = ByteWriter(1)..addVarint(value);
      expect(out.toBytes(), Varint.encode(value));
      expect(out.length, Varint.sizeOf(value));
    }
    expect(() => ByteWriter().addVarint(-1), throwsArgumentError);
  });
}

final class _Nested {
  Map<String, Object?> toJson() => <String, Object?>{
    'length': RecordEnvelope.encode(<String, Object?>{'x': 'y' * 50}).length,
  };
}
