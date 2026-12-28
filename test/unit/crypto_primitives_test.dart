/// AES-256 and PBKDF2 against the published vectors and against PointyCastle,
/// which the database used up to 2.8.1: a key or a byte that differs would
/// lock people out of their data.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';
import 'package:reaxdb_dart/src/core/encryption/aes_block.dart';
import 'package:reaxdb_dart/src/core/encryption/pbkdf2.dart';
import 'package:test/test.dart';

String _show(Uint8List bytes) => <String>[
  for (final int byte in bytes) byte.toRadixString(16).padLeft(2, '0'),
].join();

Uint8List _bytes(Random random, int length) => Uint8List.fromList(<int>[
  for (int i = 0; i < length; i++) random.nextInt(256),
]);

Uint8List _reference(
  Uint8List password,
  Uint8List salt,
  int iterations,
  int length,
) => (PBKDF2KeyDerivator(
  HMac(SHA256Digest(), 64),
)..init(Pbkdf2Parameters(salt, iterations, length))).process(password);

void main() {
  test('AES-256: the example of FIPS 197, C.3', () {
    final Aes256 aes = Aes256(
      Uint8List.fromList(List<int>.generate(32, (int i) => i)),
    );
    final Uint8List out = Uint8List(20);
    aes.encrypt(
      Uint8List.fromList(<int>[9, for (int i = 0; i < 16; i++) i * 17]),
      1,
      out,
      2,
    );
    expect(_show(out), '00008ea2b7ca516745bfeafc49904b4960890000');
  });

  test('AES-256: the same blocks as PointyCastle', () {
    final Random random = Random(11);
    for (int i = 0; i < 500; i++) {
      final Uint8List key = _bytes(random, 32);
      final Aes256 aes = Aes256(key);
      final AESEngine reference = AESEngine()..init(true, KeyParameter(key));
      // Each result is the next input, in place, as a chain finds more.
      final Uint8List block = _bytes(random, 16);
      final Uint8List expected = Uint8List.fromList(block);
      for (int j = 0; j < 20; j++) {
        aes.encrypt(block, 0, block, 0);
        reference.processBlock(Uint8List.fromList(expected), 0, expected, 0);
      }
      expect(block, expected);
    }
  });

  test('AES-256: does not keep the key it was given', () {
    final Uint8List key = Uint8List(32)..[3] = 7;
    final Aes256 aes = Aes256(key);
    final Uint8List before = Uint8List(16);
    aes.encrypt(Uint8List(16), 0, before, 0);
    key.fillRange(0, 32, 1);
    final Uint8List after = Uint8List(16);
    aes.encrypt(Uint8List(16), 0, after, 0);
    expect(after, before);
    expect(() => Aes256(Uint8List(16)), throwsArgumentError);
  });

  for (final (String password, String salt, int iterations, String key)
      in <(String, String, int, String)>[
        (
          'passwd',
          'salt',
          1,
          '55ac046e56e3089fec1691c22544b605f94185216dde0465e68b9d57c20dacbc'
              '49ca9cccf179b645991664b39d77ef317c71b845b1e30bd509112041d3a19783',
        ),
        (
          'Password',
          'NaCl',
          80000,
          '4ddcd8f60b98be21830cee5ef22701f9641a4418d04c0414aeff08876b34ab56'
              'a1d425a1225833549adb841b51c9b3176a272bdebba1d078478f62b397f33c8d',
        ),
      ]) {
    test('PBKDF2: RFC 7914, $iterations rounds', () {
      expect(
        _show(
          pbkdf2HmacSha256(
            password: utf8.encode(password),
            salt: utf8.encode(salt),
            iterations: iterations,
            length: 64,
          ),
        ),
        key,
      );
    });
  }

  test('PBKDF2: the same keys as PointyCastle, at every length', () {
    final Random random = Random(12);
    // Across 64 bytes, where a password is hashed first, and the salts that
    // fill one block and two.
    for (int length = 1; length <= 140; length++) {
      final Uint8List password = _bytes(random, length);
      final Uint8List salt = _bytes(random, 8 + random.nextInt(130));
      final int iterations = 1 + random.nextInt(12);
      final int size = 1 + random.nextInt(100);
      expect(
        pbkdf2HmacSha256(
          password: password,
          salt: salt,
          iterations: iterations,
          length: size,
        ),
        _reference(password, salt, iterations, size),
        reason: 'password $length, salt ${salt.length}, $iterations, $size',
      );
    }
  });
}
