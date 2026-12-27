/// PBKDF2 with the Web Crypto API.
library;

import 'dart:convert';
import 'dart:js_interop';
import 'dart:typed_data';

import '../core/encryption/key_derivation.dart';

/// [KeyDerivation.deriveKey], computed by the browser outside the page's
/// thread and many times faster than compiled Dart.
///
/// The Web Crypto API exists only on secure pages (https, or localhost);
/// elsewhere the key is derived in Dart, which blocks the page meanwhile.
Future<Uint8List> deriveKeyAside(
  String passphrase,
  Uint8List salt,
  int iterations,
  int length,
) async {
  final _SubtleCrypto? subtle = _crypto?.subtle;
  if (subtle == null) {
    return KeyDerivation.deriveKey(
      passphrase: passphrase,
      salt: salt,
      iterations: iterations,
      length: length,
    );
  }
  final JSObject material = await subtle
      .importKey(
        'raw',
        Uint8List.fromList(utf8.encode(passphrase)).toJS,
        'PBKDF2',
        false,
        <JSString>['deriveBits'.toJS].toJS,
      )
      .toDart;
  final JSArrayBuffer bits = await subtle
      .deriveBits(
        _Pbkdf2Params(
          name: 'PBKDF2',
          hash: 'SHA-256',
          salt: salt.toJS,
          iterations: iterations,
        ),
        material,
        length * 8,
      )
      .toDart;
  return Uint8List.fromList(bits.toDart.asUint8List());
}

@JS('crypto')
external _Crypto? get _crypto;

extension type _Crypto._(JSObject _) implements JSObject {
  external _SubtleCrypto? get subtle;
}

extension type _SubtleCrypto._(JSObject _) implements JSObject {
  external JSPromise<JSObject> importKey(
    String format,
    JSUint8Array keyData,
    String algorithm,
    bool extractable,
    JSArray<JSString> usages,
  );

  external JSPromise<JSArrayBuffer> deriveBits(
    _Pbkdf2Params algorithm,
    JSObject key,
    int length,
  );
}

extension type _Pbkdf2Params._(JSObject _) implements JSObject {
  external factory _Pbkdf2Params({
    String name,
    String hash,
    JSUint8Array salt,
    int iterations,
  });
}
