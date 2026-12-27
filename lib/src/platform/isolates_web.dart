/// The parts of `dart:isolate` that `reaxdb_background.dart` names, so it
/// compiles for a browser. Nothing here is ever reached: a database opened
/// with `background: true` in a browser runs in the page.
library;

Never _unsupported() => throw UnsupportedError('There are no isolates here');

/// Stand-in for `dart:isolate`'s class.
abstract interface class SendPort {
  /// Never called.
  void send(Object? message);
}

/// Stand-in for `dart:isolate`'s class.
final class RawReceivePort {
  /// Always throws.
  RawReceivePort([Function? handler, String debugName = '']) {
    _unsupported();
  }

  /// Never called.
  SendPort get sendPort => _unsupported();

  /// Never called.
  set handler(Function? value) => _unsupported();

  /// Never called.
  set keepIsolateAlive(bool value) => _unsupported();

  /// Never called.
  void close() => _unsupported();
}

/// Stand-in for `dart:isolate`'s class.
final class RemoteError extends Error {
  /// Creates an error with a [description].
  RemoteError(this.description, this.stack);

  /// What happened.
  final String description;

  /// Where it happened.
  final String stack;

  @override
  String toString() => description;
}

/// Stand-in for `dart:isolate`'s class.
abstract final class Isolate {
  /// Stand-in for `dart:isolate`'s constant.
  static const int immediate = 0;

  /// Never called.
  static Isolate get current => _unsupported();

  /// Never called.
  static Future<Isolate> spawn<T>(
    void Function(T message) entryPoint,
    T message, {
    SendPort? onExit,
    bool errorsAreFatal = true,
    String? debugName,
  }) => _unsupported();

  /// Never called.
  static Never exit([SendPort? port, Object? message]) => _unsupported();

  /// Never called.
  void kill({int priority = 1});

  /// Never called.
  void addOnExitListener(SendPort port, {Object? response});
}
