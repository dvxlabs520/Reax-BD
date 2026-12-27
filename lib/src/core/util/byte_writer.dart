/// A growing buffer that bytes are written straight into.
library;

import 'dart:typed_data';

import 'int64.dart';

/// Builds one byte string without a list for every piece of it.
final class ByteWriter {
  /// Creates a writer with room for [capacity] bytes before it grows.
  ByteWriter([int capacity = 256]) : _bytes = Uint8List(capacity);

  Uint8List _bytes;
  int _length = 0;

  /// The buffer. Valid until the next [ensure], and only up to [length].
  Uint8List get buffer => _bytes;

  /// How many bytes have been written.
  int get length => _length;

  set length(int value) {
    assert(value <= _bytes.length, 'Reserve the room first');
    _length = value;
  }

  /// Makes room for [count] more bytes.
  void ensure(int count) {
    final int needed = _length + count;
    if (needed <= _bytes.length) return;
    int capacity = _bytes.length < 64 ? 64 : _bytes.length * 2;
    if (capacity < needed) capacity = needed;
    _bytes = Uint8List(capacity)..setRange(0, _length, _bytes);
  }

  /// Appends one byte.
  void addByte(int byte) {
    ensure(1);
    _bytes[_length++] = byte;
  }

  /// Appends [bytes].
  void add(Uint8List bytes) {
    ensure(bytes.length);
    _bytes.setRange(_length, _length + bytes.length, bytes);
    _length += bytes.length;
  }

  /// Appends [value] as an unsigned varint, like `Varint.write`.
  void addVarint(int value) {
    if (value < 0) {
      throw ArgumentError.value(value, 'value', 'must be non-negative');
    }
    ensure(10);
    int rest = value;
    while (rest >= 0x80) {
      _bytes[_length++] = (rest & 0x7f) | 0x80;
      rest >>= 7;
    }
    _bytes[_length++] = rest;
  }

  /// Appends [value] as a little-endian 64-bit integer.
  void addInt64(int value) {
    ensure(8);
    setInt64Little(
      ByteData.sublistView(_bytes, _length, _length + 8),
      0,
      value,
    );
    _length += 8;
  }

  /// Overwrites the four bytes at [offset] with [value], little-endian.
  void setUint32(int offset, int value) {
    _bytes[offset] = value & 0xff;
    _bytes[offset + 1] = (value >> 8) & 0xff;
    _bytes[offset + 2] = (value >> 16) & 0xff;
    _bytes[offset + 3] = (value >> 24) & 0xff;
  }

  /// A copy of what was written.
  Uint8List toBytes() => _bytes.sublist(0, _length);

  /// What was written, without a copy when little room is left over. The
  /// writer must not be used afterwards.
  Uint8List takeBytes() => _bytes.length - _length <= _length ~/ 8
      ? Uint8List.sublistView(_bytes, 0, _length)
      : toBytes();
}
