import 'dart:async';
import 'dart:io';

import 'log_level.dart';
import 'log_output.dart';

/// Log output that appends formatted records to a file.
///
/// Requires `dart:io` and is therefore NOT part of the core
/// `package:reaxdb_dart/reaxdb_dart.dart` barrel (which must stay
/// web-compatible). Import it via
/// `package:reaxdb_dart/reaxdb_dart_io.dart`.
///
/// Ownership: the logger this output is attached to closes it in its own
/// `close()`. If you attach it to a per-database logger, the database's
/// `close()` closes the sink; never reuse an output after it was closed.
class FileLogOutput extends LogOutput {
  /// Opens (or creates) [filePath] for appending.
  FileLogOutput(this.filePath)
    : _sink = File(filePath).openWrite(mode: FileMode.append);

  /// The path of the log file.
  final String filePath;

  IOSink _sink;
  bool _closed = false;

  /// The last write queued. A sink refuses a write while it is flushing, so
  /// overlapping records go one after another.
  Future<void> _tail = Future<void>.value();

  /// Set while [releaseLogFile] has the file closed.
  Completer<void>? _released;

  @override
  Future<void> write(
    LogLevel level,
    String message, {
    Map<String, dynamic>? metadata,
  }) {
    if (_closed) {
      return Future<void>.value();
    }
    final String timestamp = DateTime.now().toIso8601String();
    final StringBuffer line = StringBuffer(
      '[$timestamp] ${level.label}: $message',
    );
    if (metadata != null && metadata.isNotEmpty) {
      line.write(' | metadata: $metadata');
    }
    final Future<void> done = _tail.then((_) {
      _sink.writeln(line.toString());
      return _sink.flush();
    });
    _tail = done.then((_) {}, onError: (Object _) {});
    // While the file is released nobody can wait for the record: whoever
    // does may be what the release itself is waiting for.
    return _released == null ? done : Future<void>.value();
  }

  @override
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    _released?.complete();
    _released = null;
    await _tail;
    await _sink.flush();
    await _sink.close();
  }
}

/// Closes the file of [output] until the returned function is called, so its
/// directory can be renamed (Windows refuses to rename a directory with an
/// open file in it). Records written meanwhile are kept and written then.
Future<void Function()> releaseLogFile(FileLogOutput output) async {
  if (output._closed || output._released != null) return () {};
  final Completer<void> released = output._released = Completer<void>();
  final Future<void> closed = output._tail.then((_) async {
    try {
      await output._sink.close();
    } catch (_) {
      // A log file that failed before cannot fail what is about to happen.
    }
  });
  output._tail = closed.then((_) => released.future).then((_) {
    output._sink = File(output.filePath).openWrite(mode: FileMode.append);
  });
  await closed.timeout(const Duration(seconds: 2), onTimeout: () {});
  return () {
    if (identical(output._released, released)) {
      output._released = null;
      released.complete();
    }
  };
}
