import 'dart:async';

import 'package:flutter/foundation.dart';

/// Lets the pages that share a database use it one after the other.
///
/// Leaving a page closes its database, which takes a moment. Coming straight
/// back opens it again, and that has to wait: only one may be open at a time.
class DatabaseTurn {
  DatabaseTurn._(this._done);

  static final Map<String, Future<void>> _last = <String, Future<void>>{};

  final Completer<void> _done;

  /// Waits until every earlier turn for [name] is over.
  static Future<DatabaseTurn> take(String name) async {
    final Future<void>? earlier = _last[name];
    final Completer<void> done = Completer<void>();
    _last[name] = done.future;
    if (earlier != null) await earlier;
    return DatabaseTurn._(done);
  }

  /// Completes when every page left so far has closed its database.
  @visibleForTesting
  static Future<void> idle() => Future.wait<void>(_last.values);

  /// Forgets every turn. A test starts without those of the one before it,
  /// whose databases are closed for it.
  @visibleForTesting
  static void reset() => _last.clear();

  /// Ends the turn once [closing] completes, whether or not it fails.
  void end([Future<void>? closing]) {
    if (closing == null) return _done.complete();
    closing.then(
      (_) => _done.complete(),
      onError: (Object _) => _done.complete(),
    );
  }
}
