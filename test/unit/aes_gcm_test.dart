/// The AES-256-GCM of the database against the published vectors and against
/// the implementation it took the place of.
library;

import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';
import 'package:reaxdb_dart/src/core/encryption/aes_gcm.dart';
import 'package:test/test.dart';

Uint8List _hex(String text) => Uint8List.fromList(<int>[
  for (int i = 0; i < text.length; i += 2)
    int.parse(text.substring(i, i + 2), radix: 16),
]);

String _show(Uint8List bytes) => <String>[
  for (final int byte in bytes) byte.toRadixString(16).padLeft(2, '0'),
].join();

Uint8List _seal(
  AesGcm gcm,
  Uint8List nonce,
  Uint8List associatedData,
  Uint8List plaintext, {
  int at = 0,
}) {
  final Uint8List out = Uint8List(at + plaintext.length + AesGcm.tagLength);
  gcm.seal(
    nonce: nonce,
    associatedData: associatedData,
    plaintext: plaintext,
    out: out,
    at: at,
  );
  expect(out.take(at), everyElement(0));
  return Uint8List.sublistView(out, at);
}

Uint8List _reference(
  Uint8List key,
  Uint8List nonce,
  Uint8List associatedData,
  Uint8List plaintext,
) =>
    (GCMBlockCipher(AESEngine())..init(
          true,
          AEADParameters(KeyParameter(key), 128, nonce, associatedData),
        ))
        .process(plaintext);

void main() {
  // The AES-256 cases with 96-bit nonces of "The Galois/Counter Mode of
  // Operation (GCM)", McGrew and Viega.
  const String key16 =
      'feffe9928665731c6d6a8f9467308308'
      'feffe9928665731c6d6a8f9467308308';
  const String text15 =
      'd9313225f88406e5a55909c5aff5269a86a7a9531534f7da2e4c303d8a318a72'
      '1c3c0c95956809532fcf0e2449a6b525b16aedf5aa0de657ba637b391aafd255';
  const String sealed15 =
      '522dc1f099567d07f47f37a32a84427d643a8cdcbfe5c0c97598a2bd2555d1aa'
      '8cb08e48590dbb3da7b08b1056828838c5f61e6393ba7a0abcc9f662898015ad';
  for (final (
        int number,
        String key,
        String nonce,
        String data,
        String text,
        String sealed,
        String tag,
      )
      in <(int, String, String, String, String, String, String)>[
        (
          13,
          '00' * 32,
          '00' * 12,
          '',
          '',
          '',
          '530f8afbc74536b9a963b4f1c4cb738b',
        ),
        (
          14,
          '00' * 32,
          '00' * 12,
          '',
          '00' * 16,
          'cea7403d4d606b6e074ec5d3baf39d18',
          'd0d1c8a799996bf0265b98b5d48ab919',
        ),
        (
          15,
          key16,
          'cafebabefacedbaddecaf888',
          '',
          text15,
          sealed15,
          'b094dac5d93471bdec1a502270e3cc6c',
        ),
        (
          16,
          key16,
          'cafebabefacedbaddecaf888',
          'feedfacedeadbeeffeedfacedeadbeefabaddad2',
          text15.substring(0, 120),
          sealed15.substring(0, 120),
          '76fc6ece0f4e1768cddf8853bb2d551b',
        ),
      ]) {
    test('published case $number', () {
      final AesGcm gcm = AesGcm(_hex(key));
      expect(
        _show(_seal(gcm, _hex(nonce), _hex(data), _hex(text), at: 3)),
        '$sealed$tag',
      );
      expect(
        _show(
          gcm.open(
            nonce: _hex(nonce),
            associatedData: _hex(data),
            sealed: _hex('$sealed$tag'),
          )!,
        ),
        text,
      );
    });
  }

  test('gives the same bytes as the implementation before it', () {
    final Random random = Random(3);
    Uint8List bytes(int length) => Uint8List.fromList(<int>[
      for (int i = 0; i < length; i++) random.nextInt(256),
    ]);
    for (int length = 0; length < 200; length++) {
      final Uint8List key = bytes(32);
      final AesGcm gcm = AesGcm(key);
      // The same object again and again, as the database uses it.
      for (int i = 0; i < 2; i++) {
        final Uint8List nonce = bytes(12);
        final Uint8List data = bytes(random.nextInt(70));
        final Uint8List text = bytes(i == 0 ? length : random.nextInt(90));
        final Uint8List sealed = _seal(gcm, nonce, data, text);
        expect(sealed, _reference(key, nonce, data, text), reason: '$length');
        expect(
          gcm.open(nonce: nonce, associatedData: data, sealed: sealed),
          text,
        );
      }
    }
  });

  test('a value of many blocks, whose counter carries twice', () {
    // More than 65,536 blocks. The end of the reference is enough: the tag
    // is of everything before it.
    final Uint8List key = Uint8List.fromList(
      List<int>.generate(32, (int i) => i * 7),
    );
    final Uint8List nonce = Uint8List(12)..[11] = 0xFF;
    final Uint8List data = Uint8List(5);
    final Uint8List text = Uint8List(65600 * 16 + 5);
    for (int i = 0; i < text.length; i++) {
      text[i] = (i * 31) & 0xFF;
    }
    final AesGcm gcm = AesGcm(key);
    final Uint8List sealed = _seal(gcm, nonce, data, text);
    // The keystream of block n is the cipher of the counter n + 2.
    final AESEngine aes = AESEngine()..init(true, KeyParameter(key));
    for (final int block in <int>[0, 253, 254, 255, 65533, 65534, 65599]) {
      final int counter = block + 2;
      final Uint8List input = Uint8List(16)
        ..setRange(0, 12, nonce)
        ..[13] = (counter >> 16) & 0xFF
        ..[14] = (counter >> 8) & 0xFF
        ..[15] = counter & 0xFF;
      final Uint8List pad = Uint8List(16);
      aes.processBlock(input, 0, pad, 0);
      for (int i = 0; i < 16; i++) {
        expect(sealed[block * 16 + i], text[block * 16 + i] ^ pad[i]);
      }
    }
    final Uint8List? opened = gcm.open(
      nonce: nonce,
      associatedData: data,
      sealed: sealed,
    );
    expect(opened!.length, text.length);
    bool same = true;
    for (int i = 0; i < text.length; i++) {
      same = same && opened[i] == text[i];
    }
    expect(same, isTrue);
  });

  test('any changed bit is refused', () {
    final AesGcm gcm = AesGcm(Uint8List(32)..[5] = 9);
    final Uint8List nonce = Uint8List(12)..[0] = 1;
    final Uint8List data = Uint8List.fromList(<int>[1, 2, 3]);
    final Uint8List sealed = _seal(
      gcm,
      nonce,
      data,
      Uint8List.fromList(List<int>.generate(21, (int i) => i)),
    );
    Uint8List? open({Uint8List? n, Uint8List? d, Uint8List? s}) => gcm.open(
      nonce: n ?? nonce,
      associatedData: d ?? data,
      sealed: s ?? sealed,
    );
    Iterable<Uint8List> changed(Uint8List bytes) sync* {
      for (int bit = 0; bit < bytes.length * 8; bit++) {
        yield Uint8List.fromList(bytes)..[bit >> 3] ^= 1 << (bit & 7);
      }
    }

    expect(open(), hasLength(21));
    for (final Uint8List s in changed(sealed)) {
      expect(open(s: s), isNull);
    }
    for (final Uint8List n in changed(nonce)) {
      expect(open(n: n), isNull);
    }
    for (final Uint8List d in changed(data)) {
      expect(open(d: d), isNull);
    }
    for (int length = 0; length < sealed.length; length++) {
      expect(open(s: Uint8List.sublistView(sealed, 0, length)), isNull);
    }
    // Zeros at the end are not the same as nothing.
    expect(open(d: Uint8List.fromList(<int>[...data, 0])), isNull);
    expect(open(), hasLength(21));
  });

  test('refuses keys and nonces of another length', () {
    expect(() => AesGcm(Uint8List(16)), throwsArgumentError);
    expect(
      () => _seal(
        AesGcm(Uint8List(32)),
        Uint8List(16),
        Uint8List(0),
        Uint8List(0),
      ),
      throwsArgumentError,
    );
  });
}
