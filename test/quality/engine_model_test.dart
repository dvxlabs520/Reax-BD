/// Random work on the storage engine, checked against a plain sorted map.
///
/// Writes, reads, scans, flushes and compactions run in random order, with
/// the process "killed" at random points (its files copied as they are) and
/// with disk operations failing. After each of those the engine has to hold
/// exactly what it confirmed.
///
/// Every run uses the same seeds. To search further:
///
///     REAXDB_SEED=5000 REAXDB_RUNS=200 dart test test/quality/engine_model_test.dart
@TestOn('vm')
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/src/core/storage/io_faults.dart';
import 'package:reaxdb_dart/src/core/storage/lsm_storage_engine.dart';
import 'package:reaxdb_dart/src/core/storage/storage_engine.dart';
import 'package:reaxdb_dart/src/core/wal/write_ahead_log.dart';
import 'package:test/test.dart';

import '../support/crash_copy.dart';

typedef _Model = SplayTreeMap<String, String>;

int _env(String name, int fallback) =>
    int.tryParse(Platform.environment[name] ?? '') ?? fallback;

Uint8List _b(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  final int first = _env('REAXDB_SEED', 1);
  final int runs = _env('REAXDB_RUNS', 24);
  // In groups, so that `dart test -j` spreads them and a failure names its
  // seed.
  for (int seed = first; seed < first + runs; seed++) {
    test('seed $seed', () async {
      final Directory root = Directory.systemTemp.createTempSync('reaxdb_m_');
      try {
        await _Run(seed, root).execute();
      } finally {
        IoFaults.hook = null;
        root.deleteSync(recursive: true);
      }
    }, timeout: const Timeout(Duration(minutes: 6)));
  }
}

class _Run {
  _Run(int seed, this._root) : _random = Random(seed);

  final Directory _root;
  final Random _random;

  late final SyncMode _sync = _large && _random.nextInt(4) > 0
      ? SyncMode.none
      : SyncMode.values[_random.nextInt(SyncMode.values.length)];
  late final int _keys = 5 + _random.nextInt(_large ? 12 : 200);

  /// Large in some runs: then the log is written, which under
  /// [SyncMode.none] happens every 64 KB, more often than the tables.
  late final bool _large = _random.nextBool();
  late final int _memtable = _large ? 600000 : 300 + _random.nextInt(3000);
  late final int _walFile = 200 + _random.nextInt(4000);
  late final int _levels = 2 + _random.nextInt(3);
  late final int _l0 = 1 + _random.nextInt(4);
  late final int _table = 300 + _random.nextInt(3000);
  late final int _threshold = 500 + _random.nextInt(20000);

  _Model _model = _Model();
  late LsmStorageEngine _engine;
  int _generation = 0;
  int _written = 0;

  String get _directory => p.join(_root.path, '$_generation');

  Future<LsmStorageEngine> _open() => LsmStorageEngine.open(
    directory: _directory,
    syncMode: _sync,
    memtableSizeBytes: _memtable,
    walMaxFileBytes: _walFile,
    maxLevels: _levels,
    l0CompactionTrigger: _l0,
    baseLevelTargetBytes: 4 * _table,
    levelSizeMultiplier: 2,
    targetTableBytes: _table,
    walFlushThresholdBytes: _threshold,
  );

  String _key() {
    final int k = _random.nextInt(_keys);
    if (k == 0) return '';
    return k % 7 == 0 ? 'k$k${'x' * (k * 2)}' : 'k$k';
  }

  String _value() {
    final int kind = _random.nextInt(20);
    if (kind == 0) return '';
    if (_large && kind < 2) return '${_written++}:${'v' * 66000}';
    final int length = kind == 1 ? 5000 : 60;
    return '${_written++}:${'v' * _random.nextInt(length)}';
  }

  /// Some writes, and the model once they are applied.
  (List<WriteOp>, _Model) _batch() {
    final _Model next = _Model.of(_model);
    final List<WriteOp> ops = <WriteOp>[];
    final int count = _random.nextInt(3) == 0 ? 1 + _random.nextInt(12) : 1;
    for (int i = 0; i < count; i++) {
      final String key = _key();
      if (_random.nextInt(3) == 0) {
        ops.add(WriteOp.delete(_b(key)));
        next.remove(key);
      } else {
        final String value = _value();
        ops.add(WriteOp.put(_b(key), _b(value)));
        next[key] = value;
      }
    }
    return (ops, next);
  }

  Future<List<String>> _dump({
    bool reverse = false,
    String? from,
    String? to,
    int? limit,
  }) async => <String>[
    await for (final KeyValue kv in _engine.scan(
      reverse: reverse,
      startKey: from == null ? null : _b(from),
      endKey: to == null ? null : _b(to),
      limit: limit,
    ))
      '${utf8.decode(kv.key)}=${utf8.decode(kv.value)}',
  ];

  List<String> _want(
    _Model model, {
    bool reverse = false,
    String? from,
    String? to,
    int? limit,
  }) {
    final List<String> all = <String>[
      for (final MapEntry<String, String> e in model.entries)
        if ((from == null || e.key.compareTo(from) >= 0) &&
            (to == null || e.key.compareTo(to) < 0))
          '${e.key}=${e.value}',
    ];
    final Iterable<String> ordered = reverse ? all.reversed : all;
    return (limit == null ? ordered : ordered.take(limit)).toList();
  }

  static bool _same(List<String> a, List<String> b) =>
      a.join('\n') == b.join('\n');

  /// Keeps the files as they are now, for [_resume].
  void _snapshot() =>
      copyAsKilled(_directory, p.join(_root.path, '${_generation + 1}'));

  /// Closes the engine that was "killed" and opens what [_snapshot] kept.
  Future<void> _resume() async {
    IoFaults.hook = null;
    await _engine.close();
    _generation++;
    _engine = await _open();
  }

  /// What a kill may leave under [SyncMode.none] is any earlier state, since
  /// writes are confirmed before they reach the disk.
  bool get _losesTail => _sync == SyncMode.none;

  final List<_Model> _history = <_Model>[];

  /// Everything confirmed so far is on disk: no kill can lose it now.
  void _settled() => _history
    ..clear()
    ..add(_model);

  void _confirm(_Model next) {
    _model = next;
    if (_losesTail) _history.add(next);
  }

  Future<void> _expectOneOf(List<_Model> allowed, String when) async {
    final List<String> now = await _dump();
    for (final _Model model in <_Model>[
      ...allowed,
      if (_losesTail) ..._history.reversed,
    ]) {
      if (_same(now, _want(model))) {
        _model = model;
        _settled();
        return;
      }
    }
    expect(now, _want(allowed.first), reason: when);
  }

  Future<void> _write() async {
    final (List<WriteOp> ops, _Model next) = _batch();
    await _engine.writeBatch(ops);
    _confirm(next);
  }

  Future<void> execute() async {
    _engine = await _open();
    _settled();
    for (int step = 0; step < 200; step++) {
      final int choice = _random.nextInt(100);
      if (choice < 50) {
        await _write();
      } else if (choice < 60) {
        final String key = _key();
        final Uint8List? found = await _engine.get(_b(key));
        expect(
          found == null ? null : utf8.decode(found),
          _model[key],
          reason: 'step $step, get',
        );
      } else if (choice < 72) {
        await _scanDuringWrites(step);
      } else if (choice < 77) {
        await _engine.flush();
        _settled();
      } else if (choice < 80) {
        await _engine.compact();
        _settled();
      } else if (choice < 86) {
        await _engine.close();
        _engine = await _open();
        expect(await _dump(), _want(_model), reason: 'step $step, reopened');
        _settled();
      } else if (choice < 94) {
        await _killDuringWrite(step);
      } else {
        await _failingDisk(step);
      }
    }
    await _engine.close();
    _engine = await _open();
    expect(await _dump(), _want(_model), reason: 'at the end');
    expect(
      await _dump(reverse: true),
      _want(_model, reverse: true),
      reason: 'at the end, reversed',
    );
    await _engine.close();
  }

  /// A scan shows the moment it was started, whatever happens meanwhile.
  Future<void> _scanDuringWrites(int step) async {
    final bool reverse = _random.nextBool();
    final String? from = _random.nextBool() ? _key() : null;
    final String? to = _random.nextBool() ? _key() : null;
    final int? limit = _random.nextBool() ? 1 + _random.nextInt(10) : null;
    final List<String> want = _want(
      _model,
      reverse: reverse,
      from: from,
      to: to,
      limit: limit,
    );
    final Future<List<String>> got = _dump(
      reverse: reverse,
      from: from,
      to: to,
      limit: limit,
    );
    for (int i = _random.nextInt(6); i > 0; i--) {
      await _write();
    }
    if (_random.nextInt(4) == 0) await _engine.compact();
    expect(await got, want, reason: 'step $step, scan');
  }

  /// A kill just before any disk operation of a write, or of the maintenance
  /// behind it, leaves all of that write or nothing of it.
  Future<void> _killDuringWrite(int step) async {
    // Either some operations from now, or right after one of a given kind, so
    // that rare moments get their kills too. The most delicate one gets the
    // most: a new table is in place and the log does not know yet.
    int left = _random.nextInt(30);
    final IoOp? after = switch (_random.nextInt(3)) {
      0 => null,
      1 => IoOp.manifestRename,
      _ => IoOp.values[_random.nextInt(IoOp.values.length)],
    };
    bool killed = false;
    IoOp? previous;
    String? at;
    IoFaults.hook = (IoOp op, String path, int length) {
      if (!killed && (after == null ? left-- == 0 : previous == after)) {
        killed = true;
        at = '${previous?.name} and ${op.name}';
        _snapshot();
      }
      previous = op;
      return null;
    };
    final List<_Model> possible = <_Model>[_model];
    Future<void> doing(Future<void> work, [_Model? next]) async {
      if (killed) return work;
      if (next != null) possible.add(next);
      await work;
      if (killed) return;
      if (next != null) {
        _confirm(next);
        possible
          ..clear()
          ..add(next);
      } else {
        _settled();
      }
    }

    for (int i = 0; i < 20 && !killed; i++) {
      final (List<WriteOp> ops, _Model next) = _batch();
      final bool flushes = _random.nextInt(10) == 0;
      await doing(_engine.writeBatch(ops), next);
      if (flushes && !killed) {
        await doing(_random.nextBool() ? _engine.flush() : _engine.compact());
      }
    }
    if (!killed) _snapshot();
    await _resume();
    await _expectOneOf(possible, 'step $step, killed between $at');
  }

  /// Disk operations fail for a while. What failed is not there afterwards,
  /// and what was confirmed is.
  Future<void> _failingDisk(int step) async {
    final int one = _random.nextInt(6) + 1;
    final bool rollbackFails = _random.nextBool();
    IoFaults.hook = (IoOp op, String path, int length) {
      if (op == IoOp.walTruncate) return rollbackFails ? 0 : null;
      if (_random.nextInt(one) != 0) return null;
      return length <= 1 ? 0 : _random.nextInt(length);
    };
    // Failed since the last write that worked. Only a kill can bring one
    // back, and only when its rollback failed too.
    final List<_Model> inDoubt = <_Model>[];
    for (int i = 0; i < 8; i++) {
      final (List<WriteOp> ops, _Model next) = _batch();
      try {
        await _engine.writeBatch(ops);
        _confirm(next);
        inDoubt.clear();
      } on Exception {
        inDoubt.add(next);
      }
      if (_random.nextInt(5) == 0) {
        try {
          await _engine.compact();
        } on Exception {
          // The disk is failing.
        }
      }
    }
    if (_random.nextBool()) {
      _snapshot();
      await _resume();
      await _expectOneOf(<_Model>[
        _model,
        if (rollbackFails) ...inDoubt,
      ], 'step $step, killed after faults');
    } else {
      IoFaults.hook = null;
      expect(await _dump(), _want(_model), reason: 'step $step, after faults');
    }
    await _engine.flush();
    _settled();
  }
}
