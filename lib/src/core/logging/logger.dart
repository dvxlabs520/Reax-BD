import 'dart:async';

import 'log_level.dart';
import 'log_output.dart';

/// ReaxDB logger with per-instance configuration.
///
/// Each database instance owns its own [ReaxLogger], so two databases in the
/// same process can log at different levels to different outputs. A shared
/// process-wide default remains available as [ReaxLogger.root] (also exposed
/// as the top-level [logger]) for code that is not tied to one database.
///
/// ## No-PII policy
///
/// ReaxDB never logs database key contents, value contents, encryption keys,
/// passphrases, or derived key material — at any level, including debug. Use
/// the helpers in `redaction.dart` (`Redaction.key`, `Redaction.value`) when
/// a message needs to reference a key or value.
///
/// ## Ownership
///
/// The outputs attached to a logger are owned by it: [close] closes them
/// (for example flushing and closing a `FileLogOutput` sink). A database
/// closes its own logger when the database is closed. After [close], further
/// log calls are silently dropped.
final class ReaxLogger {
  /// Creates a logger with its own level and outputs.
  ///
  /// If [outputs] is omitted, a [ConsoleLogOutput] is attached when running
  /// in a non-product build, and nothing otherwise. [name], when provided,
  /// is prefixed to every message (useful to distinguish databases).
  ReaxLogger({
    this._level = LogLevel.info,
    List<LogOutput>? outputs,
    this._enabled = true,
    this.name,
  }) : _outputs = outputs != null
           ? List<LogOutput>.of(outputs)
           : <LogOutput>[
               if (const bool.fromEnvironment('dart.vm.product') == false)
                 ConsoleLogOutput(),
             ];

  /// Process-wide default logger.
  static final ReaxLogger root = ReaxLogger();

  /// Optional name prefixed to every message.
  final String? name;

  LogLevel _level;
  bool _enabled;
  bool _closed = false;
  final List<LogOutput> _outputs;

  /// The current level threshold.
  LogLevel get level => _level;

  /// Whether logging is enabled.
  bool get isEnabled => _enabled && !_closed;

  /// Reconfigures this logger instance.
  ///
  /// When [outputs] is provided the previous outputs are replaced but NOT
  /// closed — close them yourself if this logger owned them exclusively.
  void configure({LogLevel? level, List<LogOutput>? outputs, bool? enabled}) {
    if (level != null) _level = level;
    if (outputs != null) {
      _outputs
        ..clear()
        ..addAll(outputs);
    }
    if (enabled != null) _enabled = enabled;
  }

  /// The attached outputs.
  List<LogOutput> get outputs => List<LogOutput>.unmodifiable(_outputs);

  /// The zone the logger was created in. Outputs are normally created there
  /// too, and an error never leaves the error zone it happens in: awaited
  /// from another one (a `runZonedGuarded` around the app), a failed write
  /// would not even complete.
  final Zone _zone = Zone.current;

  /// How long [close] waits for the writes in progress, and then for each
  /// output to close, before it goes on without them.
  static const Duration _closeTimeout = Duration(seconds: 5);

  /// Writes started and not finished; [close] waits for them.
  final Set<Future<void>> _writing = <Future<void>>{};

  /// Adds a log output. The logger takes ownership (see [close]).
  void addOutput(LogOutput output) => _outputs.add(output);

  /// Removes a log output without closing it.
  void removeOutput(LogOutput output) => _outputs.remove(output);

  /// Removes all outputs without closing them.
  void clearOutputs() => _outputs.clear();

  /// Sets the level threshold.
  void setLevel(LogLevel level) => _level = level;

  /// Enables or disables logging.
  void setEnabled(bool enabled) => _enabled = enabled;

  /// Logs an error message.
  Future<void> error(
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, dynamic>? metadata,
  }) {
    return _log(
      LogLevel.error,
      message,
      error: error,
      stackTrace: stackTrace,
      metadata: metadata,
    );
  }

  /// Logs a warning message.
  Future<void> warning(String message, {Map<String, dynamic>? metadata}) {
    return _log(LogLevel.warning, message, metadata: metadata);
  }

  /// Logs an info message.
  Future<void> info(String message, {Map<String, dynamic>? metadata}) {
    return _log(LogLevel.info, message, metadata: metadata);
  }

  /// Logs a debug message.
  Future<void> debug(String message, {Map<String, dynamic>? metadata}) {
    return _log(LogLevel.debug, message, metadata: metadata);
  }

  Future<void> _log(
    LogLevel level,
    String message, {
    Object? error,
    StackTrace? stackTrace,
    Map<String, dynamic>? metadata,
  }) async {
    if (_closed || !_enabled || !_level.shouldLog(level)) {
      return;
    }
    final String fullMessage = name == null ? message : '[$name] $message';
    final Map<String, dynamic> fullMetadata = <String, dynamic>{
      ...?metadata,
      if (error != null) 'error': error.toString(),
      if (stackTrace != null) 'stackTrace': stackTrace.toString(),
    };
    final Future<void> writing = _zone.run(
      () => _writeAll(
        // A copy: outputs may be added, removed or closed during a write.
        List<LogOutput>.of(_outputs),
        level,
        fullMessage,
        fullMetadata.isEmpty ? null : fullMetadata,
      ),
    );
    _writing.add(writing);
    await writing.whenComplete(() => _writing.remove(writing));
  }

  static Future<void> _writeAll(
    List<LogOutput> outputs,
    LogLevel level,
    String message,
    Map<String, dynamic>? metadata,
  ) async {
    for (final LogOutput output in outputs) {
      try {
        await output.write(level, message, metadata: metadata);
      } catch (_) {
        // A failing output must not take down the database.
      }
    }
  }

  /// Closes this logger and every attached output.
  ///
  /// Idempotent. Subsequent log calls are dropped. An output that does not
  /// answer is abandoned after five seconds: it must not keep a database from
  /// closing.
  Future<void> close() async {
    if (_closed) {
      return;
    }
    _closed = true;
    if (_outputs.isEmpty) return;
    // Records logged before this call still reach the outputs.
    await Future.wait<void>(
      _writing.toList(),
    ).timeout(_closeTimeout, onTimeout: () => const <void>[]);
    for (final LogOutput output in List<LogOutput>.of(_outputs)) {
      await _zone
          .run(() => _closeOutput(output))
          .timeout(_closeTimeout, onTimeout: () {});
    }
    _outputs.clear();
  }

  static Future<void> _closeOutput(LogOutput output) async {
    try {
      await output.close();
    } catch (_) {
      // Best effort: closing one output must not skip the others.
    }
  }
}

/// Process-wide default logger instance (same object as [ReaxLogger.root]).
@Deprecated(
  'Use ReaxLogger.root. This top-level name collides with package:logger. '
  'Removed in 3.0.',
)
final ReaxLogger logger = ReaxLogger.root;
