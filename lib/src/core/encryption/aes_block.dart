/// The AES-256 block cipher (FIPS 197), in the direction counter mode needs.
library;

import 'dart:typed_data';

/// Encrypts blocks of 16 bytes with one 256-bit key.
///
/// There is no decryption: AES-GCM encrypts a counter to seal a value and
/// also to open it.
final class Aes256 {
  /// Prepares [key], 32 bytes long. The list is not kept.
  Aes256(Uint8List key) {
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key.length', 'must be 32');
    }
    final Uint8List box = _box;
    int substitute(int word) =>
        (box[word >> 24] << 24) |
        (box[(word >> 16) & 0xFF] << 16) |
        (box[(word >> 8) & 0xFF] << 8) |
        box[word & 0xFF];
    final Uint32List keys = _keys;
    for (int i = 0; i < 8; i++) {
      keys[i] =
          (key[i * 4] << 24) |
          (key[i * 4 + 1] << 16) |
          (key[i * 4 + 2] << 8) |
          key[i * 4 + 3];
    }
    int round = 1;
    for (int i = 8; i < keys.length; i++) {
      int word = keys[i - 1];
      if (i % 8 == 0) {
        word = substitute(((word & 0xFFFFFF) << 8) | (word >> 24));
        word ^= round << 24;
        round <<= 1;
      } else if (i % 8 == 4) {
        word = substitute(word);
      }
      keys[i] = keys[i - 8] ^ word;
    }
  }

  static const int _rounds = 14;

  final Uint32List _keys = Uint32List(4 * (_rounds + 1));

  static final Uint8List _box = _makeBox();

  /// The substitution and the mixing of a column for a byte in each of the
  /// four places of a word, one after the other.
  static final Uint32List _tables = _makeTables();

  /// Encrypts the 16 bytes of [from] at [at] into [to] at [toAt].
  void encrypt(Uint8List from, int at, Uint8List to, int toAt) {
    final Uint32List keys = _keys;
    final Uint32List t = _tables;
    int a = _word(from, at) ^ keys[0];
    int b = _word(from, at + 4) ^ keys[1];
    int c = _word(from, at + 8) ^ keys[2];
    int d = _word(from, at + 12) ^ keys[3];
    int k = 4;
    for (int round = 1; round < _rounds; round++, k += 4) {
      final int na =
          t[a >> 24] ^
          t[256 + ((b >> 16) & 0xFF)] ^
          t[512 + ((c >> 8) & 0xFF)] ^
          t[768 + (d & 0xFF)] ^
          keys[k];
      final int nb =
          t[b >> 24] ^
          t[256 + ((c >> 16) & 0xFF)] ^
          t[512 + ((d >> 8) & 0xFF)] ^
          t[768 + (a & 0xFF)] ^
          keys[k + 1];
      final int nc =
          t[c >> 24] ^
          t[256 + ((d >> 16) & 0xFF)] ^
          t[512 + ((a >> 8) & 0xFF)] ^
          t[768 + (b & 0xFF)] ^
          keys[k + 2];
      d =
          t[d >> 24] ^
          t[256 + ((a >> 16) & 0xFF)] ^
          t[512 + ((b >> 8) & 0xFF)] ^
          t[768 + (c & 0xFF)] ^
          keys[k + 3];
      a = na;
      b = nb;
      c = nc;
    }
    _last(a, b, c, d, keys[k], to, toAt);
    _last(b, c, d, a, keys[k + 1], to, toAt + 4);
    _last(c, d, a, b, keys[k + 2], to, toAt + 8);
    _last(d, a, b, c, keys[k + 3], to, toAt + 12);
  }

  /// A word of the last round, which does not mix columns.
  static void _last(int a, int b, int c, int d, int key, Uint8List to, int at) {
    final Uint8List box = _box;
    to[at] = box[a >> 24] ^ (key >> 24);
    to[at + 1] = box[(b >> 16) & 0xFF] ^ ((key >> 16) & 0xFF);
    to[at + 2] = box[(c >> 8) & 0xFF] ^ ((key >> 8) & 0xFF);
    to[at + 3] = box[d & 0xFF] ^ (key & 0xFF);
  }

  static int _word(Uint8List bytes, int at) =>
      (bytes[at] << 24) |
      (bytes[at + 1] << 16) |
      (bytes[at + 2] << 8) |
      bytes[at + 3];

  /// [value] times `x` in the field of AES.
  static int _double(int value) =>
      ((value << 1) ^ ((value & 0x80) != 0 ? 0x11B : 0)) & 0xFF;

  /// The inverse of every byte in the field, and then the affine map.
  static Uint8List _makeBox() {
    final Uint8List box = Uint8List(256);
    int rotated(int value, int by) =>
        ((value << by) | (value >> (8 - by))) & 0xFF;
    // `p` goes through every byte but zero, and `q` is always its inverse.
    int p = 1;
    int q = 1;
    do {
      p ^= _double(p);
      q ^= (q << 1) & 0xFF;
      q ^= (q << 2) & 0xFF;
      q ^= (q << 4) & 0xFF;
      if ((q & 0x80) != 0) q ^= 0x09;
      box[p] =
          0x63 ^
          q ^
          rotated(q, 1) ^
          rotated(q, 2) ^
          rotated(q, 3) ^
          rotated(q, 4);
    } while (p != 1);
    box[0] = 0x63;
    return box;
  }

  static Uint32List _makeTables() {
    final Uint32List tables = Uint32List(4 * 256);
    for (int byte = 0; byte < 256; byte++) {
      final int one = _box[byte];
      final int two = _double(one);
      final int three = two ^ one;
      tables[byte] = (two << 24) | (one << 16) | (one << 8) | three;
      tables[256 + byte] = (three << 24) | (two << 16) | (one << 8) | one;
      tables[512 + byte] = (one << 24) | (three << 16) | (two << 8) | one;
      tables[768 + byte] = (one << 24) | (one << 16) | (three << 8) | two;
    }
    return tables;
  }
}
