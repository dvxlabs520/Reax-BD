/// PBKDF2 with HMAC-SHA256 (RFC 8018).
library;

import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Derives [length] bytes from [password] and [salt] with [iterations]
/// rounds.
///
/// `package:crypto` does the first round. The others, hundreds of thousands
/// of them, always hash 32 bytes after the same block, so they start from
/// what that block leaves, and make no objects.
Uint8List pbkdf2HmacSha256({
  required Uint8List password,
  required Uint8List salt,
  required int iterations,
  required int length,
}) {
  final Hmac hmac = Hmac(sha256, password);
  final Uint8List key = Uint8List(64);
  key.setAll(
    0,
    password.length > 64 ? sha256.convert(password).bytes : password,
  );
  final Uint32List inner = _afterPad(key, 0x36);
  final Uint32List outer = _afterPad(key, 0x5C);

  final Uint32List w = Uint32List(64);
  final Uint32List state = Uint32List(8);
  final Uint32List sum = Uint32List(8);
  final Uint8List out = Uint8List(length);
  for (int block = 1, at = 0; at < length; block++) {
    final ByteData first = ByteData.sublistView(
      Uint8List.fromList(
        hmac.convert(<int>[
          ...salt,
          (block >> 24) & 0xFF,
          (block >> 16) & 0xFF,
          (block >> 8) & 0xFF,
          block & 0xFF,
        ]).bytes,
      ),
    );
    for (int i = 0; i < 8; i++) {
      sum[i] = state[i] = first.getUint32(i * 4);
    }
    for (int round = 1; round < iterations; round++) {
      _hashAfter(inner, state, w);
      _hashAfter(outer, state, w);
      for (int i = 0; i < 8; i++) {
        sum[i] ^= state[i];
      }
    }
    for (int i = 0; i < 32 && at < length; i++, at++) {
      out[at] = (sum[i >> 2] >> (24 - 8 * (i & 3))) & 0xFF;
    }
  }
  return out;
}

/// The hash after one block, [key] with every byte changed by [pad].
Uint32List _afterPad(Uint8List key, int pad) {
  final Uint32List w = Uint32List(64);
  for (int i = 0; i < 64; i++) {
    w[i >> 2] |= (key[i] ^ pad) << (24 - 8 * (i & 3));
  }
  final Uint32List state = Uint32List.fromList(_start);
  _compress(state, w);
  return state;
}

/// Replaces [state], a hash, with the hash of it after the block that left
/// [from].
void _hashAfter(Uint32List from, Uint32List state, Uint32List w) {
  for (int i = 0; i < 8; i++) {
    w[i] = state[i];
    state[i] = from[i];
  }
  w[8] = 0x80000000;
  for (int i = 9; i < 15; i++) {
    w[i] = 0;
  }
  w[15] = (64 + 32) * 8;
  _compress(state, w);
}

/// Adds the block in the first 16 words of [w] to [state]. SHA-256, FIPS
/// 180-4.
void _compress(Uint32List state, Uint32List w) {
  const int mask = 0xFFFFFFFF;
  for (int i = 16; i < 64; i++) {
    final int x = w[i - 15];
    final int y = w[i - 2];
    final int s0 = ((x >> 7) | (x << 25)) ^ ((x >> 18) | (x << 14)) ^ (x >> 3);
    final int s1 =
        ((y >> 17) | (y << 15)) ^ ((y >> 19) | (y << 13)) ^ (y >> 10);
    w[i] = (w[i - 16] + (s0 & mask) + w[i - 7] + (s1 & mask)) & mask;
  }
  int a = state[0];
  int b = state[1];
  int c = state[2];
  int d = state[3];
  int e = state[4];
  int f = state[5];
  int g = state[6];
  int h = state[7];
  final Uint32List k = _constants;
  for (int i = 0; i < 64; i++) {
    final int s1 =
        (((e >> 6) | (e << 26)) ^
            ((e >> 11) | (e << 21)) ^
            ((e >> 25) | (e << 7))) &
        mask;
    final int choice = g ^ (e & (f ^ g));
    final int one = h + s1 + choice + k[i] + w[i];
    final int s0 =
        (((a >> 2) | (a << 30)) ^
            ((a >> 13) | (a << 19)) ^
            ((a >> 22) | (a << 10))) &
        mask;
    final int majority = (a & b) | (c & (a | b));
    h = g;
    g = f;
    f = e;
    e = (d + one) & mask;
    d = c;
    c = b;
    b = a;
    a = (one + s0 + majority) & mask;
  }
  state[0] = (state[0] + a) & mask;
  state[1] = (state[1] + b) & mask;
  state[2] = (state[2] + c) & mask;
  state[3] = (state[3] + d) & mask;
  state[4] = (state[4] + e) & mask;
  state[5] = (state[5] + f) & mask;
  state[6] = (state[6] + g) & mask;
  state[7] = (state[7] + h) & mask;
}

const List<int> _start = <int>[
  0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
  0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
];

final Uint32List _constants = Uint32List.fromList(const <int>[
  0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, //
  0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
  0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
  0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
  0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc,
  0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
  0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
  0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
  0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
  0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
  0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3,
  0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
  0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5,
  0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
  0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
  0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
]);
