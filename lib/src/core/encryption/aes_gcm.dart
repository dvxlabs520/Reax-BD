/// AES-256-GCM (NIST SP 800-38D) for many short values under one key.
library;

import 'dart:typed_data';

import 'package:pointycastle/export.dart' show AESEngine, KeyParameter;

/// Seals and opens values with one AES-256 key, 96-bit nonces and 128-bit
/// tags.
///
/// The block cipher is `package:pointycastle`'s. Its GCM mode expands the key
/// again for every value and authenticates one bit at a time, which made it
/// take most of the time of an encrypted database. This does the first once
/// and the second a byte at a time, with a table made from the key, and gives
/// the same bytes. Like the cipher's own tables, it is not meant to resist an
/// attacker who can time memory accesses inside this process.
final class AesGcm {
  /// Prepares [key], 32 bytes long. The list is not kept.
  AesGcm(Uint8List key) {
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key.length', 'must be 32');
    }
    _aes.init(true, KeyParameter(Uint8List.fromList(key)));
    _makeTable();
  }

  /// Length of a nonce in bytes.
  static const int nonceLength = 12;

  /// Length of an authentication tag in bytes.
  static const int tagLength = 16;

  static const int _blockLength = 16;

  final AESEngine _aes = AESEngine();

  /// `b * H` for every byte `b`, four 32-bit words each, where `H` is the
  /// hash key.
  final Uint32List _table = Uint32List(256 * 4);

  /// What the eight bits that leave a hash on the right add on its left.
  static final Uint32List _reduction = _makeReduction();

  final Uint8List _counter = Uint8List(_blockLength);
  final Uint8List _pad = Uint8List(_blockLength);
  final Uint8List _tag = Uint8List(tagLength);

  // The hash so far.
  int _h0 = 0;
  int _h1 = 0;
  int _h2 = 0;
  int _h3 = 0;

  /// Encrypts [plaintext] and writes the ciphertext and then its tag to
  /// [out] at [at], where [nonce] and [associatedData] are authenticated too.
  void seal({
    required Uint8List nonce,
    required Uint8List associatedData,
    required Uint8List plaintext,
    required Uint8List out,
    required int at,
  }) {
    final int length = plaintext.length;
    _start(nonce);
    _applyPad(plaintext, 0, length, out, at);
    _computeTag(nonce, associatedData, out, at, length);
    out.setRange(at + length, at + length + tagLength, _tag);
  }

  /// Decrypts [sealed], a ciphertext followed by its tag, or returns null
  /// when the tag is not the one of these bytes, [nonce], [associatedData]
  /// and key. Nothing is decrypted before the tag is checked.
  Uint8List? open({
    required Uint8List nonce,
    required Uint8List associatedData,
    required Uint8List sealed,
  }) {
    final int length = sealed.length - tagLength;
    if (length < 0) return null;
    _computeTag(nonce, associatedData, sealed, 0, length);
    int difference = 0;
    for (int i = 0; i < tagLength; i++) {
      difference |= _tag[i] ^ sealed[length + i];
    }
    if (difference != 0) return null;
    final Uint8List plaintext = Uint8List(length);
    _start(nonce);
    _applyPad(sealed, 0, length, plaintext, 0);
    return plaintext;
  }

  /// Sets the counter to the block that belongs to the tag.
  void _start(Uint8List nonce) {
    if (nonce.length != nonceLength) {
      throw ArgumentError.value(nonce.length, 'nonce.length', 'must be 12');
    }
    _counter.setRange(0, nonceLength, nonce);
    _counter[12] = 0;
    _counter[13] = 0;
    _counter[14] = 0;
    _counter[15] = 1;
  }

  /// Counter mode over `from[start, start + length)`.
  void _applyPad(
    Uint8List from,
    int start,
    int length,
    Uint8List to,
    int toStart,
  ) {
    final Uint8List counter = _counter;
    final Uint8List pad = _pad;
    for (int done = 0; done < length; done += _blockLength) {
      for (int i = 15; i >= 12; i--) {
        final int next = (counter[i] + 1) & 0xFF;
        counter[i] = next;
        if (next != 0) break;
      }
      _aes.processBlock(counter, 0, pad, 0);
      final int left = length - done;
      final int n = left < _blockLength ? left : _blockLength;
      for (int i = 0; i < n; i++) {
        to[toStart + done + i] = from[start + done + i] ^ pad[i];
      }
    }
  }

  /// Computes the tag of `from[start, start + length)`, a ciphertext.
  void _computeTag(
    Uint8List nonce,
    Uint8List associatedData,
    Uint8List from,
    int start,
    int length,
  ) {
    _h0 = _h1 = _h2 = _h3 = 0;
    _hash(associatedData, 0, associatedData.length);
    _hash(from, start, length);
    // Both lengths in bits, as 64-bit numbers.
    _h0 ^= associatedData.length ~/ 0x20000000;
    _h1 ^= (associatedData.length * 8) & 0xFFFFFFFF;
    _h2 ^= length ~/ 0x20000000;
    _h3 ^= (length * 8) & 0xFFFFFFFF;
    _multiply();
    _start(nonce);
    _aes.processBlock(_counter, 0, _tag, 0);
    _xorWord(_tag, 0, _h0);
    _xorWord(_tag, 4, _h1);
    _xorWord(_tag, 8, _h2);
    _xorWord(_tag, 12, _h3);
  }

  static void _xorWord(Uint8List bytes, int at, int word) {
    bytes[at] ^= word >> 24;
    bytes[at + 1] ^= (word >> 16) & 0xFF;
    bytes[at + 2] ^= (word >> 8) & 0xFF;
    bytes[at + 3] ^= word & 0xFF;
  }

  /// Adds `bytes[start, start + length)` to the hash, filled up with zeros
  /// to whole blocks.
  void _hash(Uint8List bytes, int start, int length) {
    final int end = start + length;
    int at = start;
    for (; at + _blockLength <= end; at += _blockLength) {
      _h0 ^= _word(bytes, at);
      _h1 ^= _word(bytes, at + 4);
      _h2 ^= _word(bytes, at + 8);
      _h3 ^= _word(bytes, at + 12);
      _multiply();
    }
    if (at == end) return;
    final Uint8List last = _pad;
    final int n = end - at;
    for (int i = 0; i < _blockLength; i++) {
      last[i] = i < n ? bytes[at + i] : 0;
    }
    _h0 ^= _word(last, 0);
    _h1 ^= _word(last, 4);
    _h2 ^= _word(last, 8);
    _h3 ^= _word(last, 12);
    _multiply();
  }

  static int _word(Uint8List bytes, int at) =>
      (bytes[at] << 24) |
      (bytes[at + 1] << 16) |
      (bytes[at + 2] << 8) |
      bytes[at + 3];

  /// Multiplies the hash by the hash key, from its last byte to its first.
  void _multiply() {
    final Uint32List table = _table;
    final Uint32List reduction = _reduction;
    int z0 = 0;
    int z1 = 0;
    int z2 = 0;
    int z3 = 0;
    int word = _h3;
    for (int i = 0; i < 16; i++) {
      if (i == 4) word = _h2;
      if (i == 8) word = _h1;
      if (i == 12) word = _h0;
      final int entry = (word & 0xFF) * 4;
      word >>= 8;
      final int out = z3 & 0xFF;
      z3 = ((z3 >> 8) | ((z2 & 0xFF) << 24)) ^ table[entry + 3];
      z2 = ((z2 >> 8) | ((z1 & 0xFF) << 24)) ^ table[entry + 2];
      z1 = ((z1 >> 8) | ((z0 & 0xFF) << 24)) ^ table[entry + 1];
      z0 = (z0 >> 8) ^ reduction[out] ^ table[entry];
    }
    _h0 = z0;
    _h1 = z1;
    _h2 = z2;
    _h3 = z3;
  }

  /// In a hash the first bit is the one of the lowest power, so multiplying
  /// by `x` moves the bits to the right, and one that leaves comes back as
  /// `x^128 = x^7 + x^2 + x + 1`.
  void _makeTable() {
    final Uint8List key = Uint8List(_blockLength);
    _aes.processBlock(Uint8List(_blockLength), 0, key, 0);
    int w0 = _word(key, 0);
    int w1 = _word(key, 4);
    int w2 = _word(key, 8);
    int w3 = _word(key, 12);
    for (int bit = 0x80; bit > 0; bit >>= 1) {
      _table[bit * 4] = w0;
      _table[bit * 4 + 1] = w1;
      _table[bit * 4 + 2] = w2;
      _table[bit * 4 + 3] = w3;
      final int out = w3 & 1;
      w3 = (w3 >> 1) | ((w2 & 1) << 31);
      w2 = (w2 >> 1) | ((w1 & 1) << 31);
      w1 = (w1 >> 1) | ((w0 & 1) << 31);
      w0 = (w0 >> 1) ^ (out == 1 ? 0xE1000000 : 0);
    }
    for (int bit = 2; bit < 256; bit <<= 1) {
      for (int rest = 1; rest < bit; rest++) {
        for (int word = 0; word < 4; word++) {
          _table[(bit + rest) * 4 + word] =
              _table[bit * 4 + word] ^ _table[rest * 4 + word];
        }
      }
    }
  }

  static Uint32List _makeReduction() {
    final Uint32List reduction = Uint32List(256);
    for (int byte = 0; byte < 256; byte++) {
      int low = byte;
      int high = 0;
      for (int i = 0; i < 8; i++) {
        final int out = low & 1;
        low >>= 1;
        high = (high >> 1) ^ (out == 1 ? 0xE1000000 : 0);
      }
      reduction[byte] = high;
    }
    return reduction;
  }
}
