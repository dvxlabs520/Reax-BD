/// The [DatabaseHost] of the platform this is compiled for.
library;

export 'host_io.dart'
    if (dart.library.js_interop) 'host_web.dart'
    show databaseHost;
