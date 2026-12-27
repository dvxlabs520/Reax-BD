/// `dart:io`-dependent additions to ReaxDB.
///
/// Adds [FileLogOutput] to `package:reaxdb_dart/reaxdb_dart.dart`. Import it
/// only in code that never runs in a browser, where there are no files.
library;

export 'src/core/logging/file_log_output.dart' show FileLogOutput;
