/// `dart:io`, `dart:isolate` and `FileLogOutput`, or in a browser what the
/// tests that also run there need of them.
///
/// A test that really works with files or isolates has `testOn: 'vm'`.
library;

export 'io_native.dart' if (dart.library.js_interop) 'io_web.dart';
