/// The few browser APIs ReaxDB needs: IndexedDB and Web Locks.
library;

import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import '../core/errors/exceptions.dart';

/// Names of the two object stores of a database.
const String entriesStore = 'entries';

/// Holds the header document, and the marker [IndexedDatabase.sync] writes.
const String metaStore = 'meta';

const int _formatVersion = 1;

/// An open IndexedDB database with ReaxDB's two object stores.
///
/// A browser may drop the connection of a page it had suspended. The next
/// write then opens another one, unless the user has cleared the site's data
/// meanwhile: that fails, instead of storing a few entries as if they were
/// the whole database.
final class IndexedDatabase {
  IndexedDatabase._(this.path, this._name, _IDBDatabase database) {
    _use(database);
  }

  /// The path given to `ReaxDB.open`.
  final String path;
  final String _name;
  _IDBDatabase? _connection;
  bool _closed = false;

  static String _nameOf(String path) => 'reaxdb:$path';

  /// Opens the database of [path]. When there is none, returns null, or
  /// creates it with [create].
  static Future<IndexedDatabase?> open(
    String path, {
    required bool create,
  }) async {
    final String name = _nameOf(path);
    final _IDBDatabase? database = await _connect(path, name, create: create);
    if (database == null) return null;
    final IndexedDatabase opened = IndexedDatabase._(path, name, database);
    if (create) _open[path] = opened;
    return opened;
  }

  static Future<_IDBDatabase?> _connect(
    String path,
    String name, {
    required bool create,
  }) async {
    final Completer<_IDBDatabase?> done = Completer<_IDBDatabase?>();
    bool absent = false;
    final _IDBOpenDBRequest request;
    try {
      final _IDBFactory? factory = _indexedDB;
      if (factory == null) throw UnsupportedError('no IndexedDB');
      request = factory.open(name, _formatVersion);
    } catch (error) {
      throw _failure(
        'This browser does not let the page use IndexedDB',
        path,
        error,
      );
    }
    request
      ..onupgradeneeded = ((JSAny? _) {
        if (create) {
          (request.result! as _IDBDatabase)
            ..createObjectStore(entriesStore)
            ..createObjectStore(metaStore);
        } else {
          // Undoes the creation: looking for a database must not make one.
          absent = true;
          request.transaction!.abort();
        }
      }).toJS
      ..onsuccess = ((JSAny? _) {
        done.complete(request.result! as _IDBDatabase);
      }).toJS
      ..onerror = ((_IDBEvent event) {
        event.preventDefault();
        if (absent) {
          done.complete(null);
        } else {
          done.completeError(
            _failure('Cannot open the database', path, request.error),
          );
        }
      }).toJS;
    return done.future;
  }

  /// The open databases, for [debugDropConnection].
  static final Map<String, IndexedDatabase> _open = <String, IndexedDatabase>{};

  void _use(_IDBDatabase database) {
    _connection = database;
    database
      ..onclose = ((JSAny? _) {
        if (identical(_connection, database)) _connection = null;
      }).toJS
      // Another page wants to delete it: the lock says this one is using it.
      ..onversionchange = ((JSAny? _) {}).toJS;
  }

  /// Runs [body] in one transaction and completes once it is committed.
  ///
  /// [durable] waits for the data to reach the disk. Everything happens in
  /// [body] itself: a transaction ends as soon as it has nothing to do.
  Future<void> _write(
    void Function(_IDBTransaction transaction) body, {
    required bool durable,
  }) async {
    if (_closed) throw const DatabaseClosedException('The database is closed');
    _IDBTransaction? transaction;
    final _IDBDatabase? connection = _connection;
    if (connection != null) {
      try {
        transaction = _begin(connection, 'readwrite', durable: durable);
      } catch (_) {
        _connection = null; // closing already: open another connection
      }
    }
    if (transaction == null) {
      final _IDBDatabase? database = await _connect(path, _name, create: false);
      if (database == null) {
        throw StorageException(
          'The data of this site was deleted from the browser while the '
          'database was open. Close it and open it again to start a new one',
          path: path,
        );
      }
      _use(database);
      transaction = _begin(database, 'readwrite', durable: durable);
    }
    final Completer<void> done = Completer<void>();
    final _IDBTransaction current = transaction;
    current
      ..oncomplete = ((JSAny? _) {
        done.complete();
      }).toJS
      ..onabort = ((JSAny? _) {
        done.completeError(
          _failure('The browser did not store the write', path, current.error),
        );
      }).toJS;
    try {
      body(current);
    } catch (error) {
      try {
        current.abort();
      } catch (_) {
        // It ended by itself.
      }
      done.future.ignore();
      throw _failure('The browser did not store the write', path, error);
    }
    await done.future;
  }

  static _IDBTransaction _begin(
    _IDBDatabase database,
    String mode, {
    bool durable = false,
  }) => database.transaction(
    <JSString>[entriesStore.toJS, metaStore.toJS].toJS,
    mode,
    _TransactionOptions(durability: durable ? 'strict' : 'relaxed'),
  );

  /// Applies [changes] to the entries atomically; a null value deletes.
  Future<void> commit(
    Iterable<(Uint8List key, Uint8List? value)> changes, {
    required bool durable,
  }) => _write((_IDBTransaction transaction) {
    final _IDBObjectStore store = transaction.objectStore(entriesStore);
    for (final (Uint8List key, Uint8List? value) in changes) {
      if (value == null) {
        store.delete(_toJs(key));
      } else {
        store.put(_toJs(value), _toJs(key));
      }
    }
  }, durable: durable);

  /// Replaces everything in the database atomically.
  Future<void> replaceAll(
    Uint8List header,
    Iterable<(Uint8List key, Uint8List? value)> entries,
  ) => _write((_IDBTransaction transaction) {
    final _IDBObjectStore store = transaction.objectStore(entriesStore)
      ..clear();
    for (final (Uint8List key, Uint8List? value) in entries) {
      store.put(_toJs(value!), _toJs(key));
    }
    transaction.objectStore(metaStore).put(_toJs(header), 'header'.toJS);
  }, durable: true);

  /// Makes everything committed so far durable: a browser that writes a
  /// transaction through to the disk writes the earlier ones too.
  Future<void> sync() => _write((_IDBTransaction transaction) {
    transaction
        .objectStore(metaStore)
        .put(DateTime.now().millisecondsSinceEpoch.toJS, 'synced'.toJS);
  }, durable: true);

  /// The header document, or null in a new database.
  Future<Uint8List?> readHeader() async {
    final JSAny? value = await _result(
      _begin(
        _connection!,
        'readonly',
      ).objectStore(metaStore).get('header'.toJS),
    );
    return value == null ? null : _toDart(value);
  }

  /// Replaces the header document.
  Future<void> writeHeader(Uint8List document) =>
      _write((_IDBTransaction transaction) {
        transaction.objectStore(metaStore).put(_toJs(document), 'header'.toJS);
      }, durable: true);

  /// Calls [visit] with every entry, in key order.
  Future<void> load(void Function(Uint8List key, Uint8List value) visit) async {
    // In pieces, so a large database does not need twice its size at once.
    // Each piece has a transaction of its own: one does not outlive an await.
    const int piece = 4096;
    _IDBKeyRange? after;
    while (true) {
      final _IDBObjectStore store = _begin(
        _connection!,
        'readonly',
      ).objectStore(entriesStore);
      final Future<JSAny?> keysRead = _result(store.getAllKeys(after, piece));
      final Future<JSAny?> valuesRead = _result(store.getAll(after, piece));
      final List<JSAny?> keys = ((await keysRead)! as JSArray<JSAny?>).toDart;
      final List<JSAny?> values =
          ((await valuesRead)! as JSArray<JSAny?>).toDart;
      for (int i = 0; i < keys.length; i++) {
        visit(_toDart(keys[i]!), _toDart(values[i]!));
      }
      if (keys.length < piece) return;
      after = _IDBKeyRange.lowerBound(keys.last!, true);
    }
  }

  Future<JSAny?> _result(_IDBRequest request) {
    final Completer<JSAny?> done = Completer<JSAny?>();
    request
      ..onsuccess = ((JSAny? _) {
        done.complete(request.result);
      }).toJS
      ..onerror = ((JSAny? _) {
        done.completeError(
          _failure('Cannot read the database', path, request.error),
        );
      }).toJS;
    return done.future;
  }

  /// Closes the connection once the transactions under way are done.
  void close() {
    if (identical(_open[path], this)) _open.remove(path);
    _closed = true;
    _connection?.close();
    _connection = null;
  }

  /// Deletes the database of [path].
  static Future<void> delete(String path) {
    final Completer<void> done = Completer<void>();
    final _IDBOpenDBRequest request = _indexedDB!.deleteDatabase(_nameOf(path));
    request
      ..onsuccess = ((JSAny? _) {
        done.complete();
      }).toJS
      ..onerror = ((JSAny? _) {
        done.completeError(
          _failure('Cannot delete the database', path, request.error),
        );
      }).toJS;
    return done.future;
  }
}

/// Closes the connection of the open database [path] as a browser does when
/// it suspends the page. For tests. Not exported.
void debugDropConnection(String path) =>
    IndexedDatabase._open[path]!._connection!.close();

StorageException _failure(String what, String path, Object? cause) {
  String detail = '';
  if (cause != null) {
    final String text = cause.toString();
    detail = ': $text';
    if (text.contains('QuotaExceeded')) {
      detail += '. The browser has no more room for this site';
    }
  }
  return StorageException('$what$detail', path: path, cause: cause);
}

/// A copy when [bytes] is part of a larger buffer: storing a view would
/// store the whole buffer.
JSUint8Array _toJs(Uint8List bytes) =>
    (bytes.lengthInBytes == bytes.buffer.lengthInBytes
            ? bytes
            : Uint8List.fromList(bytes))
        .toJS;

/// [value], a `Uint8Array` or (for a key) an `ArrayBuffer`, as Dart bytes.
Uint8List _toDart(JSAny value) {
  final Uint8List bytes = value.isA<JSArrayBuffer>()
      ? (value as JSArrayBuffer).toDart.asUint8List()
      : (value as JSUint8Array).toDart;
  // In WebAssembly this wraps a JavaScript object, and every byte read from
  // it crosses the border: bring them over once.
  return const bool.fromEnvironment('dart.tool.dart2wasm')
      ? Uint8List.fromList(bytes)
      : bytes;
}

// -- Web Locks ------------------------------------------------------------------

/// The exclusive right to use one database, among all the pages of a site.
final class PageLock {
  PageLock._(this._hold, this._released);

  final Completer<void> _hold;
  final Future<void> _released;

  /// Takes the lock of [path], or returns null when another page has it.
  ///
  /// Browsers offer locks only on secure pages (https, or localhost).
  /// Elsewhere the lock is granted without any protection.
  static Future<PageLock?> acquire(String path) async {
    final _LockManager? locks = _navigator?.locks;
    final Completer<void> hold = Completer<void>();
    if (locks == null) return PageLock._(hold, hold.future);
    final Completer<bool> granted = Completer<bool>();
    final Future<void> released = locks
        .request(
          'reaxdb:$path',
          _LockOptions(ifAvailable: true),
          ((JSAny? lock) {
            granted.complete(lock != null);
            return (lock == null ? Future<void>.value() : hold.future).toJS;
          }).toJS,
        )
        .toDart
        .then((_) {});
    released.catchError((Object error) {
      if (!granted.isCompleted) {
        granted.completeError(
          _failure('Cannot lock the database', path, error),
        );
      }
    }).ignore();
    return await granted.future ? PageLock._(hold, released) : null;
  }

  /// Gives the lock up.
  Future<void> release() async {
    if (!_hold.isCompleted) _hold.complete();
    await _released;
  }
}

// -- bindings -------------------------------------------------------------------

@JS('indexedDB')
external _IDBFactory? get _indexedDB;

@JS('navigator')
external _Navigator? get _navigator;

extension type _Navigator._(JSObject _) implements JSObject {
  external _LockManager? get locks;
}

extension type _LockManager._(JSObject _) implements JSObject {
  external JSPromise<JSAny?> request(
    String name,
    _LockOptions options,
    JSFunction callback,
  );
}

extension type _LockOptions._(JSObject _) implements JSObject {
  external factory _LockOptions({bool ifAvailable});
}

extension type _IDBFactory._(JSObject _) implements JSObject {
  external _IDBOpenDBRequest open(String name, int version);
  external _IDBOpenDBRequest deleteDatabase(String name);
}

extension type _IDBEvent._(JSObject _) implements JSObject {
  external void preventDefault();
}

extension type _IDBRequest._(JSObject _) implements JSObject {
  external JSAny? get result;
  external JSObject? get error;
  external set onsuccess(JSFunction handler);
  external set onerror(JSFunction handler);
}

extension type _IDBOpenDBRequest._(JSObject _) implements _IDBRequest {
  external _IDBTransaction? get transaction;
  external set onupgradeneeded(JSFunction handler);
}

extension type _TransactionOptions._(JSObject _) implements JSObject {
  external factory _TransactionOptions({String durability});
}

extension type _IDBDatabase._(JSObject _) implements JSObject {
  external _IDBTransaction transaction(
    JSArray<JSString> stores,
    String mode,
    _TransactionOptions options,
  );
  external _IDBObjectStore createObjectStore(String name);
  external void close();
  external set onclose(JSFunction handler);
  external set onversionchange(JSFunction handler);
}

extension type _IDBTransaction._(JSObject _) implements JSObject {
  external _IDBObjectStore objectStore(String name);
  external void abort();
  external JSObject? get error;
  external set oncomplete(JSFunction handler);
  external set onabort(JSFunction handler);
}

extension type _IDBObjectStore._(JSObject _) implements JSObject {
  external _IDBRequest get(JSAny key);
  external _IDBRequest put(JSAny value, JSAny key);
  external _IDBRequest delete(JSAny key);
  external _IDBRequest clear();
  external _IDBRequest getAll(_IDBKeyRange? query, int count);
  external _IDBRequest getAllKeys(_IDBKeyRange? query, int count);
}

@JS('IDBKeyRange')
extension type _IDBKeyRange._(JSObject _) implements JSObject {
  external static _IDBKeyRange lowerBound(JSAny bound, bool open);
}
