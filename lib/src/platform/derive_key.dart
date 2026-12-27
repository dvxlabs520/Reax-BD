/// PBKDF2 without blocking the caller, however the platform allows it.
library;

export 'derive_key_io.dart' if (dart.library.js_interop) 'derive_key_web.dart';
