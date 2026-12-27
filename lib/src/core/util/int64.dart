/// Signed 64-bit integers in byte data, on every platform.
///
/// Compiled to JavaScript every Dart number is a double: `ByteData` has no
/// 64-bit accessors there, and an `int` is any number without a fraction,
/// however large.
library;

import 'dart:typed_data';

/// Whether numbers are JavaScript numbers.
const bool _jsNumbers = identical(0, 0.0);

const double _two63 = 9223372036854775808;

/// Whether [value] is really an integer that fits in 64 bits. Always true
/// except in JavaScript, where -0.0, infinity and 1e300 are `int` too.
bool fitsInt64(int value) {
  if (!_jsNumbers) return true;
  final double number = value.toDouble();
  return number >= -_two63 &&
      number < _two63 &&
      !(number == 0 && number.isNegative);
}

/// Writes [value] at [offset] of [data], little-endian.
void setInt64Little(ByteData data, int offset, int value) {
  if (_jsNumbers) {
    final int high = (value / 4294967296).floor();
    data
      ..setUint32(offset, value - high * 4294967296, Endian.little)
      ..setInt32(offset + 4, high, Endian.little);
  } else {
    data.setInt64(offset, value, Endian.little);
  }
}

/// Reads the integer at [offset] of [data], little-endian. In JavaScript an
/// integer beyond 2^53 is rounded to the nearest one it can represent.
int getInt64Little(ByteData data, int offset) => _jsNumbers
    ? data.getInt32(offset + 4, Endian.little) * 4294967296 +
          data.getUint32(offset, Endian.little)
    : data.getInt64(offset, Endian.little);
