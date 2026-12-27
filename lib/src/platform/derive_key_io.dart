/// PBKDF2 in a background isolate.
library;

import 'dart:isolate';
import 'dart:typed_data';

import '../core/encryption/key_derivation.dart';

/// [KeyDerivation.deriveKey] on a short-lived isolate.
///
/// A function of its own so the closure handed to `Isolate.run` captures
/// only these four sendable arguments.
Future<Uint8List> deriveKeyAside(
  String passphrase,
  Uint8List salt,
  int iterations,
  int length,
) => Isolate.run<Uint8List>(
  () => KeyDerivation.deriveKey(
    passphrase: passphrase,
    salt: salt,
    iterations: iterations,
    length: length,
  ),
  debugName: 'reaxdb-pbkdf2',
);
