/// `dart:isolate`, or stand-ins for it in a browser, which has none.
library;

export 'dart:isolate' if (dart.library.js_interop) 'isolates_web.dart';
