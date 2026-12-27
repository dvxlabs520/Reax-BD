/// Random work through the public API that writes down everything it sees.
///
/// `compare.dart` runs it with the published version and with this code: both
/// logs have to be the same. It therefore uses only what the oldest version
/// to compare with has.
///
///     dart run workload.dart <seed> <disk|memory|background|encrypted> \
///         <directory> <operations>
///
/// Left out on purpose, because the answer depends on the moment and not on
/// the version: entries that expire during the run, and which documents a
/// query without order returns when it has a limit.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';

Future<void> main(List<String> arguments) async {
  final _Workload workload = _Workload(
    seed: int.parse(arguments[0]),
    mode: arguments[1],
    directory: arguments[2],
    operations: int.parse(arguments[3]),
  );
  await runZonedGuarded(
    workload.run,
    (Object e, StackTrace s) => workload.log('UNCAUGHT $e\n$s'),
  );
  await workload.close();
  exit(0);
}

/// A text for any value that is the same for equal values.
String show(Object? value) => switch (value) {
  Uint8List() => 'L[${value.join(',')}]',
  String() => '"${value.replaceAll('\n', r'\n')}"',
  List<Object?>() => 'L[${value.map(show).join(',')}]',
  Map<Object?, Object?>() =>
    '{${value.entries.map((MapEntry<Object?, Object?> e) => '${show(e.key)}:${show(e.value)}').join(',')}}',
  DateTime() => value.toUtc().toIso8601String(),
  _ => '$value',
};

class _NotStorable {}

class _Workload {
  _Workload({
    required int seed,
    required this.mode,
    required this.directory,
    required this.operations,
  }) : _random = Random(seed),
       _watches = seed.isEven,
       _expires = seed % 4 < 2;

  final String mode;
  final String directory;
  final int operations;
  final Random _random;
  final bool _watches;

  /// Runs with expiry leave out `query.update`: 2.8.0 made it keep the
  /// expiry, which 2.7.0 lost.
  final bool _expires;

  late final IOSink _out = File('$directory/log').openWrite();
  late ReaxDB _db;
  late EncryptionConfig _encryption = mode == 'encrypted'
      ? EncryptionConfig.aes256(key: _encryptionKey(7))
      : const EncryptionConfig.none();
  late final SyncMode _sync = _random.nextBool() ? SyncMode.none : SyncMode.os;
  int _step = 0;

  final List<String> _events = <String>[];
  final List<StreamSubscription<DatabaseChangeEvent>> _subscriptions =
      <StreamSubscription<DatabaseChangeEvent>>[];

  static Uint8List _encryptionKey(int first) => Uint8List(32)..[0] = first;

  void log(String line) => _out.writeln('$_step $line');

  Future<void> close() async {
    await _out.flush();
    await _out.close();
  }

  Future<ReaxDB> _open() => ReaxDB.open(
    path: '$directory/db',
    encryption: _encryption,
    syncMode: _sync,
    background: mode == 'background',
    keepInMemory: mode == 'memory',
    memtableSizeBytes: 16 * 1024,
    cacheMaxEntries: 20,
  );

  Future<void> _try(String name, Future<Object?> Function() body) async {
    try {
      log('$name -> ${show(await body())}');
    } catch (e) {
      log('$name threw ${e.runtimeType}');
    }
  }

  // Values --------------------------------------------------------------------

  int _below(int max) => _random.nextInt(max);
  T _pick<T>(List<T> from) => from[_below(from.length)];

  String _key() => switch (_below(12)) {
    0 || 4 => _below(200) == 0 ? '' : 'k${_below(300)}',
    1 => 'big${_below(50)}',
    2 => 'ñ€\u{1F600}${_below(5)}',
    3 || 6 => 'items:${_below(80)}',
    5 => _below(60) == 0 ? '\u0000x' : 'k*${_below(3)}',
    7 => 'a:b:${_below(4)}',
    _ => 'users:${_below(60)}',
  };

  Map<String, dynamic> _document() => <String, dynamic>{
    'n': _below(10),
    if (_random.nextBool())
      's': _pick(<String>['a', 'b', 'ab', '', 'z\u0000', 'é']),
    if (_below(3) == 0) 'n2': _random.nextDouble() * 10,
    if (_below(4) == 0) 'nul': null,
    if (_below(4) == 0)
      'nested': <String, dynamic>{
        'x': _below(5),
        'l': <Object?>[1, 'a', null],
      },
    if (_below(5) == 0)
      'mix': _pick(<Object?>[
        1,
        1.5,
        '1',
        true,
        null,
        <Object?>[1],
        9007199254740991,
      ]),
  };

  Object? _value(String key) {
    if (key.contains(':') && _below(12) != 0) return _document();
    return switch (_below(15)) {
      0 => null,
      1 => _below(1000),
      2 => _random.nextDouble(),
      3 => _random.nextBool(),
      4 => 'text ${_below(100)}',
      5 => Uint8List.fromList(List<int>.generate(_below(8), (int i) => i)),
      6 => <int>[1, 2, _below(255)],
      7 => <int>[1, -2, 300],
      8 => <Object?>[
        'a',
        1,
        null,
        <String, Object?>{'q': 1},
      ],
      9 => 'x' * _below(3000),
      10 => _document(),
      11 => <int>[],
      12 => <String, Object?>{
        'd': 1.5,
        'deep': <String, Object?>{
          'a': <Object?>[
            1,
            <String, Object?>{'b': 'c'},
          ],
        },
      },
      13 => _below(4) == 0 ? _NotStorable() : 'ok',
      _ => 'y' * 500,
    };
  }

  DateTime? _expiry() => _expires && _below(6) == 0
      ? DateTime.utc(2098, 2, 3, 4, 5, 6, _below(1000))
      : null;

  // Events --------------------------------------------------------------------

  void _watch() {
    if (!_watches) return;
    void add(String name, Stream<DatabaseChangeEvent> stream) =>
        _subscriptions.add(
          stream.listen(
            (DatabaseChangeEvent e) => _events.add(
              '$name ${e.type.name} ${show(e.key)} ${show(e.value)}',
            ),
            onError: (Object e) => _events.add('$name error ${e.runtimeType}'),
            onDone: () => _events.add('$name done'),
          ),
        );
    add('all', _db.watch('*'));
    add('key', _db.watchKey('users:3'));
    add('prefix', _db.watchPrefix('k1'));
    add('glob', _db.watch('*s:1*'));
    add('collection', _db.watchCollection('items'));
  }

  /// Writes the events down, those of each stream in the order they came.
  Future<void> _logEvents() async {
    // Until no more arrive, which in the background takes a while.
    int seen = -1;
    while (seen != _events.length) {
      seen = _events.length;
      await Future<void>.delayed(
        Duration(milliseconds: mode == 'background' ? 10 : 2),
      );
    }
    for (final String stream in <String>[
      'all',
      'key',
      'prefix',
      'glob',
      'collection',
    ]) {
      for (final String event in _events) {
        if (event.startsWith('$stream ')) log('  event $event');
      }
    }
    _events.clear();
  }

  // Work ----------------------------------------------------------------------

  Future<List<Object?>> _entries(ReaxDB db) async => <Object?>[
    await for (final ReaxEntry<Object?> e in db.scan<Object?>())
      <Object?>[e.key, e.value, e.expiresAt],
  ];

  List<String> _indexes(ReaxDB db) =>
      <String>[for (final IndexDefinition index in db.listIndexes()) index.name]
        ..sort();

  Future<void> run() async {
    _db = await _open();
    _watch();
    for (_step = 0; _step < operations; _step++) {
      await _operation();
      if (_step % 25 == 0) await _logEvents();
      if (_step % 400 == 399) await _try('entries', () => _entries(_db));
    }
    await _try('entries', () => _entries(_db));
    await _logEvents();
    await _db.close();
    _db = await _open();
    await _try('reopened', () => _entries(_db));
    await _try('indexes', () async => _indexes(_db));
    await _db.close();
  }

  Future<void> _operation() async {
    final int kind = _below(100);
    if (kind < 25) return _put();
    if (kind < 31) {
      final Map<String, Object?> batch = <String, Object?>{};
      for (int i = _below(30); i > 0; i--) {
        final String key = _key();
        batch[key] = _value(key);
      }
      final DateTime? expiry = _expiry();
      return _try('putBatch', () => _db.putBatch(batch, expiresAt: expiry));
    }
    if (kind < 43) return _get();
    if (kind < 45) {
      final String key = _key();
      return _try('exists', () => _db.exists(key));
    }
    if (kind < 50) {
      final String key = _key();
      return _try('delete ${show(key)}', () => _db.delete(key));
    }
    if (kind < 52) {
      final List<String> keys = <String>[
        for (int i = _below(20); i >= 0; i--) _key(),
      ];
      return _try('deleteBatch', () => _db.deleteBatch(keys));
    }
    if (kind < 58) return _scan();
    if (kind < 65) return _transaction();
    if (kind < 69) return _compareAndSwap();
    if (kind < 84) return _query();
    if (kind < 89) {
      final String collection = _pick(<String>['users', 'items']);
      final List<String> fields = _pick(<List<String>>[
        <String>['n'],
        <String>['s'],
        <String>['n', 's'],
        <String>['nested.x'],
        <String>['mix'],
        <String>['n2'],
      ]);
      if (kind < 87) {
        await _try(
          'createIndex $collection $fields',
          () => _db.createIndex(collection, fields),
        );
      } else {
        await _try(
          'dropIndex $collection $fields',
          () => _db.dropIndex(collection, fields),
        );
      }
      return _try('indexes', () async => _indexes(_db));
    }
    if (kind < 91) return _import();
    if (kind < 93) return _try('flush', () => _db.flush());
    if (kind < 94) return _try('compact', () => _db.compact());
    if (kind < 95) {
      return _try('info', () async => (await _db.info()).entryCount);
    }
    if (kind < 96) return _export();
    if (kind < 97) return _restart();
    return _burst();
  }

  Future<void> _put() async {
    final String key = _key();
    final Object? value = _value(key);
    final DateTime? expiry = _expiry();
    final SyncMode? sync = _below(30) == 0 ? SyncMode.full : null;
    await _try(
      'put ${show(key)}',
      () => _db.put(key, value, expiresAt: expiry, sync: sync),
    );
  }

  Future<void> _get() {
    final String key = _key();
    return switch (_below(8)) {
      0 => _try('get int', () => _db.get<int>(key)),
      1 => _try('get map', () => _db.get<Map<String, dynamic>>(key)),
      2 => _try('get text', () => _db.get<String>(key)),
      3 => _try('get list', () => _db.get<List<dynamic>>(key)),
      4 => _try('get number', () => _db.get<num>(key)),
      5 => _try(
        'getBatch',
        () => _db.getBatch<Object?>(<String>[
          for (int i = 0; i < 8; i++) 'users:$i',
        ]),
      ),
      _ => _try('get ${show(key)}', () => _db.get<Object>(key)),
    };
  }

  Future<void> _scan() async {
    final bool reverse = _random.nextBool();
    final int? limit = _random.nextBool() ? _below(20) : null;
    if (_below(3) > 0) {
      final String prefix = _pick(<String>['k1', 'users:', 'items:', '', 'ñ']);
      return _try(
        'scanPrefix $prefix $reverse $limit',
        () async => <Object?>[
          await for (final ReaxEntry<Object?> e in _db.scanPrefix<Object?>(
            prefix,
            reverse: reverse,
            limit: limit,
          ))
            <Object?>[e.key, e.value, e.expiresAt],
        ],
      );
    }
    final String start = _key();
    final String end = _key();
    await _try(
      'scan',
      () async => <Object?>[
        await for (final ReaxEntry<Object?> e in _db.scan<Object?>(
          startKey: start,
          endKey: end,
          reverse: reverse,
          limit: limit,
        ))
          <Object?>[e.key, e.value],
      ],
    );
    await _try(
      'keys',
      () => _db.keys(prefix: 'u', reverse: reverse, limit: limit).toList(),
    );
  }

  Future<void> _transaction() async {
    final IsolationLevel level = _pick(IsolationLevel.values);
    final bool fails = _below(5) == 0;
    final List<(int, String, Object?)> work = <(int, String, Object?)>[];
    for (int i = _below(6); i >= 0; i--) {
      final String key = _key();
      work.add((_below(3), key, _value(key)));
    }
    final DateTime? expiry = _expiry();
    await _try(
      'transaction ${level.name}',
      () => _db.transaction<Object?>((ReaxTransaction tx) async {
        final List<Object?> read = <Object?>[];
        for (final (int kind, String key, Object? value) in work) {
          switch (kind) {
            case 0:
              read.add(await tx.get<Object?>(key));
            case 1:
              await tx.put(key, value, expiresAt: expiry);
            default:
              await tx.delete(key);
          }
        }
        if (fails) throw const FormatException();
        return read;
      }, isolationLevel: level),
    );
  }

  Future<void> _compareAndSwap() async {
    final String key = _key();
    final Object? next = _value(key);
    Object? current;
    try {
      current = await _db.get<Object?>(key);
    } on ReaxDbException {
      // An invalid key, which is what this step is about.
    }
    final Object? expected = _random.nextBool() ? current : 5;
    await _try(
      'compareAndSwap ${show(key)}',
      () => _db.compareAndSwap<Object?>(key, expected, next),
    );
  }

  Future<void> _query() async {
    final String collection = _pick(<String>['users', 'items', 'a']);
    final QueryBuilder query = _db.query(collection);
    final StringBuffer about = StringBuffer(collection);
    int conditions = 0;
    for (int i = _below(3); i > 0; i--) {
      conditions++;
      final String field = _pick(<String>[
        'n',
        's',
        'n2',
        'nested.x',
        'mix',
        'nul',
      ]);
      final Object? value = switch (field) {
        's' => _pick(<String>['a', 'b', '', 'ab']),
        'mix' => _pick(<Object?>[1, '1', true, null, 9007199254740991]),
        _ => _below(10),
      };
      final int operator = _below(9);
      about.write(' $field/$operator/${show(value)}');
      switch (operator) {
        case 0 || 1:
          query.whereEquals(field, value);
        case 2:
          query.whereNotEquals(field, value);
        case 3:
          query.whereGreaterThan(field, value);
        case 4:
          query.whereLessThanOrEqual(field, value);
        case 5:
          query.whereBetween(field, 2, 6);
        case 6:
          query.whereIn(field, <Object?>[value, 3, 'b', 3, 7, null]);
        case 7:
          query.whereGreaterThanOrEqual(field, value);
        default:
          query.whereContains(field, value);
      }
    }

    List<String> texts(List<Map<String, dynamic>> documents) =>
        documents.map(show).toList()..sort();

    switch (_below(12)) {
      case 0:
        await _try('count $about', query.count);
      case 1:
        final Map<String, dynamic> changes = <String, dynamic>{
          'n': _below(10),
          if (_random.nextBool()) 'updated': _below(5),
        };
        if (!_expires) {
          await _try('update $about', () => query.update(changes));
        }
      case 2:
        if (conditions > 0) await _try('delete $about', query.delete);
      case 3:
        await _try(
          'distinct $about',
          () async => (await query.distinct('mix')).map(show).toList()..sort(),
        );
      case 4:
        await _try(
          'found one $about',
          () async => await query.findOne() != null,
        );
      case 5 || 6 || 7:
        final String by = _pick(<String>['n', 's', 'mix']);
        final bool descending = _random.nextBool();
        query.orderBy(by, descending: descending);
        if (_random.nextBool()) query.limit(1 + _below(8));
        if (_below(3) == 0) query.offset(_below(5));
        // Documents that tie may come in any order.
        await _try(
          'find $about by $by $descending',
          () async => <Object?>[
            for (final Map<String, dynamic> d in await query.find()) d[by],
          ],
        );
      default:
        await _try('find $about', () async => texts(await query.find()));
    }
  }

  Future<void> _import() async {
    final Map<String, Object?> entries = <String, Object?>{};
    for (int i = 0; i < 40; i++) {
      final String key = _key();
      entries[key] = _value(key);
    }
    final bool skip = _random.nextBool();
    final bool reports = _random.nextBool();
    await _try('import', () async {
      final ImportReport report = await _db.importEntries(
        Stream<MapEntry<String, Object?>>.fromIterable(entries.entries),
        batchSize: 7,
        skipExisting: skip,
        onProgress: reports ? (_) {} : null,
      );
      return '${report.imported} ${report.skipped} ${report.failed}';
    });
  }

  Future<void> _export() async {
    final String archive = '$directory/archive';
    final EncryptionConfig? encryption = _random.nextBool()
        ? EncryptionConfig.aes256(key: _encryptionKey(1))
        : null;
    await _try(
      'export',
      () => _db.exportTo(
        archive,
        encryption: encryption ?? const EncryptionConfig.none(),
      ),
    );
    await _try('restore', () async {
      final ReaxDB copy = await ReaxDB.importFrom(
        archivePath: archive,
        path: '$directory/restored',
        archiveEncryption: encryption,
        overwrite: true,
        syncMode: SyncMode.none,
      );
      final Object found = <Object?>[await _entries(copy), _indexes(copy)];
      await copy.close();
      return found;
    });
  }

  Future<void> _restart() async {
    await _logEvents();
    if (_below(3) == 0) {
      _encryption = _encryption is NoEncryptionConfig
          ? EncryptionConfig.aes256(key: _encryptionKey(_below(255)))
          : const EncryptionConfig.none();
      await _try('rekey', () async {
        _db = await _db.rekey(_encryption);
        return _db.encryptionInfo['type'];
      });
    } else {
      await _try('close', () => _db.close());
      await _try('get after close', () => _db.get<Object?>('x'));
      await _try('open', () async {
        _db = await _open();
        return _indexes(_db);
      });
    }
    await _logEvents();
    for (final StreamSubscription<DatabaseChangeEvent> s in _subscriptions) {
      await s.cancel();
    }
    _subscriptions.clear();
    _watch();
  }

  /// Writes that do not wait for each other.
  Future<void> _burst() async {
    final List<(String, Object?)> writes = <(String, Object?)>[];
    for (int i = 0; i < 10; i++) {
      final String key = _key();
      writes.add((key, _value(key)));
    }
    await _try('burst', () {
      return Future.wait(<Future<Object?>>[
        for (final (String key, Object? value) in writes)
          () async {
            try {
              await _db.put(key, value);
              return 'ok';
            } catch (e) {
              return '${e.runtimeType}';
            }
          }(),
      ]);
    });
  }
}
