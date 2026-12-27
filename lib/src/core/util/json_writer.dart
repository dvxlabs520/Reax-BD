/// JSON straight to UTF-8 bytes.
library;

import 'dart:typed_data';

import 'byte_writer.dart';

/// Appends [value] to [out] exactly as `utf8.encode(jsonEncode(value))`
/// would write it, without making the string first.
///
/// Returns false, leaving [out] with an unfinished value, for anything but
/// maps with string keys, lists, strings, finite numbers, booleans and null.
/// The caller then uses `jsonEncode`, which knows what to do with it.
bool writeJson(ByteWriter out, Object? value) {
  try {
    return _write(out, value, 0);
  } catch (_) {
    // From a map or list of the caller's own. `jsonEncode` will report it.
    return false;
  }
}

/// Deeper values, and those that contain themselves, are for `jsonEncode`.
const int _maxDepth = 200;

const int _quote = 0x22;
const int _backslash = 0x5C;

bool _write(ByteWriter out, Object? value, int depth) {
  if (value is String) {
    _writeString(out, value);
    return true;
  }
  // Checked for integers too: in JavaScript infinity is one.
  if (value is num && !value.isFinite) return false;
  if (value is int) {
    _writeInt(out, value);
    return true;
  }
  if (value is double) {
    _writeAscii(out, value.toString());
    return true;
  }
  if (value is bool) {
    _writeAscii(out, value ? 'true' : 'false');
    return true;
  }
  if (value == null) {
    _writeAscii(out, 'null');
    return true;
  }
  if (depth >= _maxDepth) return false;
  if (value is List) {
    out.addByte(0x5B);
    for (int i = 0; i < value.length; i++) {
      if (i > 0) out.addByte(0x2C);
      if (!_write(out, value[i], depth + 1)) return false;
    }
    out.addByte(0x5D);
    return true;
  }
  if (value is Map) {
    out.addByte(0x7B);
    bool first = true;
    bool supported = true;
    value.forEach((dynamic key, dynamic element) {
      if (!supported) return;
      if (key is! String) {
        supported = false;
        return;
      }
      if (!first) out.addByte(0x2C);
      first = false;
      _writeString(out, key);
      out.addByte(0x3A);
      supported = _write(out, element, depth + 1);
    });
    out.addByte(0x7D);
    return supported;
  }
  return false;
}

void _writeAscii(ByteWriter out, String text) {
  out.ensure(text.length);
  final Uint8List bytes = out.buffer;
  int at = out.length;
  for (int i = 0; i < text.length; i++) {
    bytes[at++] = text.codeUnitAt(i);
  }
  out.length = at;
}

void _writeInt(ByteWriter out, int value) {
  // Zero can be -0.0 in JavaScript, where large integers can have an
  // exponent too.
  if (value <= 0 || value > 999999999999999) {
    _writeAscii(out, value.toString());
    return;
  }
  int digits = 0;
  for (int rest = value; rest > 0; rest ~/= 10) {
    digits++;
  }
  out.ensure(digits);
  final Uint8List bytes = out.buffer;
  int at = out.length + digits;
  out.length = at;
  for (int rest = value; rest > 0; rest ~/= 10) {
    bytes[--at] = 0x30 + rest % 10;
  }
}

/// How much of a string is written before asking for more room.
const int _blockUnits = 1024;

void _writeString(ByteWriter out, String text) {
  final int length = text.length;
  out.addByte(_quote);
  int i = 0;
  while (i < length) {
    final int end = length - i > _blockUnits ? i + _blockUnits : length;
    // No character takes more than six bytes: an escape.
    out.ensure((end - i) * 6);
    final Uint8List bytes = out.buffer;
    int at = out.length;
    while (i < end) {
      final int unit = text.codeUnitAt(i++);
      if (unit < 0x80) {
        if (unit >= 0x20 && unit != _quote && unit != _backslash) {
          bytes[at++] = unit;
        } else {
          at = _escape(bytes, at, unit);
        }
      } else if (unit < 0x800) {
        bytes[at++] = 0xC0 | (unit >> 6);
        bytes[at++] = 0x80 | (unit & 0x3F);
      } else if (unit & 0xF800 != 0xD800) {
        bytes[at++] = 0xE0 | (unit >> 12);
        bytes[at++] = 0x80 | ((unit >> 6) & 0x3F);
        bytes[at++] = 0x80 | (unit & 0x3F);
      } else if (unit < 0xDC00 &&
          i < length &&
          text.codeUnitAt(i) & 0xFC00 == 0xDC00) {
        final int low = text.codeUnitAt(i++);
        final int rune = 0x10000 + ((unit & 0x3FF) << 10) + (low & 0x3FF);
        bytes[at++] = 0xF0 | (rune >> 18);
        bytes[at++] = 0x80 | ((rune >> 12) & 0x3F);
        bytes[at++] = 0x80 | ((rune >> 6) & 0x3F);
        bytes[at++] = 0x80 | (rune & 0x3F);
      } else {
        // Half of a surrogate pair, which UTF-8 cannot hold.
        at = _escapeUnit(bytes, at, unit);
      }
    }
    out.length = at;
  }
  out.addByte(_quote);
}

int _escape(Uint8List bytes, int at, int unit) {
  final int short = switch (unit) {
    _quote || _backslash => unit,
    0x08 => 0x62,
    0x09 => 0x74,
    0x0A => 0x6E,
    0x0C => 0x66,
    0x0D => 0x72,
    _ => 0,
  };
  if (short == 0) return _escapeUnit(bytes, at, unit);
  bytes[at] = _backslash;
  bytes[at + 1] = short;
  return at + 2;
}

int _escapeUnit(Uint8List bytes, int at, int unit) {
  bytes[at] = _backslash;
  bytes[at + 1] = 0x75;
  for (int i = 0; i < 4; i++) {
    final int digit = (unit >> (12 - 4 * i)) & 0xF;
    bytes[at + 2 + i] = digit < 10 ? 0x30 + digit : 0x57 + digit;
  }
  return at + 6;
}
