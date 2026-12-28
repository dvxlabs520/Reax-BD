/// Regression tests for the storage defects fixed in 2.8.0.
///
/// Each one fails on 2.7.0 and passes now. "Kill" means copying the files
/// of a live database, which is what the next process would find.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/src/core/platform/native_io.dart';
import 'package:reaxdb_dart/src/core/storage/io_faults.dart';
import 'package:reaxdb_dart/src/core/storage/lsm_storage_engine.dart';
import 'package:reaxdb_dart/src/core/storage/sstable.dart';
import 'package:reaxdb_dart/src/core/storage/storage_engine.dart';
import 'package:reaxdb_dart/src/core/transactions/lock_manager.dart';
import 'package:reaxdb_dart/src/core/util/record_codec.dart';
import 'package:test/test.dart';

Uint8List _b(String text) => Uint8List.fromList(utf8.encode(text));

void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('reaxdb_engine_271_');
  });

  tearDown(() async {
    IoFaults.hook = null;
    await ReaxDB.closeAll();
    root.deleteSync(recursive: true);
  });

  String at(String name) => p.join(root.path, name);

  /// Copies the files of a live database at [from].
  String kill(String from, String to) {
    for (final FileSystemEntity e in Directory(
      from,
    ).listSync(recursive: true)) {
      if (e is! File || p.basename(e.path).startsWith('LOCK')) continue;
      File(p.join(at(to), p.relative(e.path, from: from)))
        ..createSync(recursive: true)
        ..writeAsBytesSync(e.readAsBytesSync());
    }
    return at(to);
  }

  List<File> logs(String path) =>
      Directory(path)
          .listSync(recursive: true)
          .whereType<File>()
          .where((File f) => f.path.endsWith('.wal'))
          .toList()
        ..sort((File a, File b) => a.path.compareTo(b.path));

  void cut(File file, int bytes) {
    final RandomAccessFile raf = file.openSync(mode: FileMode.append);
    raf
      ..truncateSync(raf.lengthSync() - bytes)
      ..closeSync();
  }

  for (final bool transaction in <bool>[false, true]) {
    test('a torn ${transaction ? 'transaction' : 'batch'} never comes back, '
        'whatever later sessions write', () async {
      Future<void> write(ReaxDB db, Map<String, Object?> values) => transaction
          ? db.transaction((ReaxTransaction tx) async {
              for (final MapEntry<String, Object?> e in values.entries) {
                await tx.put(e.key, e.value);
              }
            })
          : db.putBatch(values);

      ReaxDB db = await ReaxDB.open(path: at('s1'));
      await db.put('a', 'old');
      await write(db, <String, Object?>{'a': 'NEW', 'b': 'NEW', 'c': 'NEW'});
      final String second = kill(at('s1'), 's2');
      cut(logs(second).last, 60);

      Future<List<Object?>> read() async => <Object?>[
        for (final String key in <String>['a', 'b', 'c']) await db.get(key),
      ];
      db = await ReaxDB.open(path: second);
      expect(await read(), <Object?>['old', null, null]);
      await write(db, <String, Object?>{'x': 1, 'y': 2});
      db = await ReaxDB.open(path: kill(second, 's3'));
      expect(await read(), <Object?>['old', null, null]);
      expect(await db.get<int>('y'), 2);
    });
  }

  test('reads fail, and do not hang, when a table cannot be opened', () async {
    final String path = at('t.sst');
    final SSTable table = await SSTable.create(
      filePath: path,
      entries: <SSTableEntry>[
        for (int i = 0; i < 9; i++) SSTableEntry(_b('k$i'), _b('v')),
      ],
    );
    File(path).renameSync('$path.away'); // stands for "too many open files"
    final List<Object?> results = await Future.wait(<Future<Object?>>[
      for (int i = 0; i < 9; i++)
        table
            .get(_b('k$i'))
            .then<Object?>((_) => null, onError: (Object e) => e),
    ]).timeout(const Duration(seconds: 20));
    expect(results, everyElement(isA<FileSystemException>()));
    File('$path.away').renameSync(path);
    expect((await table.get(_b('k3')))!.value, _b('v'));
    await table.close();
  });

  test('a log segment is durable before the next one is created', () async {
    final List<String> order = <String>[];
    final LsmStorageEngine engine = await LsmStorageEngine.open(
      directory: at('db'),
      syncMode: SyncMode.os,
      walMaxFileBytes: 4096,
    );
    IoFaults.hook = (IoOp op, String path, int length) {
      if (op == IoOp.walSync || op == IoOp.walCreate) order.add(op.name);
      return null;
    };
    for (int i = 0; logs(at('db')).length < 2; i++) {
      await engine.put(_b('k$i'), Uint8List(200));
    }
    IoFaults.hook = null;
    await engine.close();
    expect(order, <String>['walSync', 'walCreate']);
  });

  test('a damaged length is reported, not thrown', () {
    for (final List<int> tail in <List<int>>[
      <int>[0, 0, 0, 0, ...List<int>.filled(9, 255), 1, 7, 7, 7],
      <int>[0, 0, 0, 0, ...List<int>.filled(8, 255), 127, 7, 7, 7],
    ]) {
      expect(
        RecordReader(Uint8List.fromList(tail), 0).next().status,
        isNot(RecordReadStatus.ok),
      );
    }
  });

  test('a log that ends in garbage is repaired', () async {
    ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.put('a', 1);
    final String copy = kill(at('db'), 'copy');
    logs(copy).last.writeAsBytesSync(<int>[
      9, 9, 9, 9, ...List<int>.filled(9, 255), 1, 7, 7, //
    ], mode: FileMode.append);
    db = await ReaxDB.open(path: copy);
    expect(await db.get<int>('a'), 1);
  });

  test('a lost MANIFEST is reported and no table is deleted', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.put('a', 1);
    await db.close();
    int tables() => Directory(at('db'))
        .listSync(recursive: true)
        .where((FileSystemEntity e) => e.path.endsWith('.sst'))
        .length;
    expect(tables(), 1);
    File(p.join(at('db'), 'tables', 'MANIFEST')).deleteSync();
    await expectLater(
      ReaxDB.open(path: at('db')),
      throwsA(isA<CorruptionException>()),
    );
    expect(tables(), 1);
  });

  test('every deadlock closed by one request is broken', () async {
    final LockManager locks = LockManager(
      defaultTimeout: const Duration(seconds: 30),
    );
    await locks.acquire('b', 1, LockType.exclusive);
    await locks.acquire('a', 2, LockType.shared);
    await locks.acquire('a', 3, LockType.shared);
    Future<Object?> request(int tx, String key, LockType type) => locks
        .acquire(key, tx, type)
        .then<Object?>(
          (_) => null,
          onError: (Object e) {
            locks.releaseAll(tx);
            return e;
          },
        );
    final Future<Object?> second = request(2, 'b', LockType.shared);
    final Future<Object?> third = request(3, 'b', LockType.shared);
    final Object? first = await request(
      1,
      'a',
      LockType.exclusive,
    ).timeout(const Duration(seconds: 10));
    expect(first, isNull);
    expect(await second, isA<DeadlockException>());
    expect(await third, isA<DeadlockException>());
  });

  test('compact reclaims deleted keys', () async {
    final LsmStorageEngine engine = await LsmStorageEngine.open(
      directory: at('db'),
      syncMode: SyncMode.none,
    );
    await engine.put(_b('keep'), _b('v'));
    for (int round = 0; round < 3; round++) {
      await engine.writeBatch(<WriteOp>[
        for (int i = 0; i < 1000; i++) WriteOp.put(_b('q:$i'), _b('v')),
      ]);
      await engine.flush();
      await engine.writeBatch(<WriteOp>[
        for (int i = 0; i < 1000; i++) WriteOp.delete(_b('q:$i')),
      ]);
      await engine.compact();
      expect(engine.stats.sstableSizeBytes, lessThan(1000));
    }
    expect(await engine.scan().length, 1);
    await engine.close();
  });

  test('a write whose fsync fails is seen the same everywhere', () async {
    ReaxDB db = await ReaxDB.open(path: at('db'), syncMode: SyncMode.os);
    await db.createIndex('u', <String>['a']);
    await db.put('u:1', <String, dynamic>{'a': 'old'});
    final List<Object?> events = <Object?>[];
    db.watch('*').listen((DatabaseChangeEvent e) => events.add(e.value));
    IoFaults.hook = (IoOp op, String path, int length) =>
        op == IoOp.walSync ? 0 : null;
    final Map<String, dynamic> updated = <String, dynamic>{'a': 'new'};
    await expectLater(
      db.put('u:1', updated, sync: SyncMode.full),
      throwsA(isA<StorageException>()),
    );
    IoFaults.hook = null;
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(await db.get<Object?>('u:1'), updated);
    expect(await db.query('u').whereEquals('a', 'new').count(), 1);
    expect(events, <Object?>[updated]);
    await db.close();
    db = await ReaxDB.open(path: at('db'));
    expect(await db.get<Object?>('u:1'), updated);
  });

  test('a write that failed and could not be undone stays out', () async {
    final LsmStorageEngine engine = await LsmStorageEngine.open(
      directory: at('db'),
    );
    await engine.put(_b('a'), _b('1'));
    int? noTruncate(IoOp op) => op == IoOp.walTruncate ? 0 : null;
    // Written whole, but its fsync failed.
    IoFaults.hook = (IoOp op, String path, int length) =>
        op == IoOp.walSync ? 0 : noTruncate(op);
    await expectLater(engine.put(_b('ghost'), _b('x')), throwsA(anything));
    IoFaults.hook = (IoOp op, String path, int length) => noTruncate(op);
    await engine.put(_b('c'), _b('3'));
    // Written in part: several whole records, then half of one.
    IoFaults.hook = (IoOp op, String path, int length) =>
        op == IoOp.walWrite ? length - 40 : noTruncate(op);
    await expectLater(
      engine.writeBatch(<WriteOp>[
        for (int i = 0; i < 5; i++) WriteOp.put(_b('t$i'), _b('x')),
      ]),
      throwsA(anything),
    );
    IoFaults.hook = (IoOp op, String path, int length) => noTruncate(op);
    await engine.put(_b('d'), _b('4'));
    IoFaults.hook = null;

    final LsmStorageEngine next = await LsmStorageEngine.open(
      directory: kill(at('db'), 'copy'),
    );
    expect(
      await next.scan().map((KeyValue e) => utf8.decode(e.key)).toList(),
      <String>['a', 'c', 'd'],
    );
    await next.close();
    await engine.close();
  });

  test('open files can be counted', () {
    final int before = _descriptors();
    final List<RandomAccessFile> files = <RandomAccessFile>[
      for (int i = 0; i < 300; i++)
        File(at('file $i')).openSync(mode: FileMode.write),
    ];
    // Other suites open and close files of this process meanwhile.
    expect(_descriptors(), greaterThan(before + 200));
    for (final RandomAccessFile file in files) {
      file.closeSync();
    }
    expect(_descriptors(), lessThan(before + 100));
  }, testOn: 'mac-os || linux');

  test('a failed open releases its files', () async {
    final LsmStorageEngine engine = await LsmStorageEngine.open(
      directory: at('db'),
      walMaxFileBytes: 2048,
    );
    for (int i = 0; i < 40; i++) {
      await engine.put(_b('k$i'), Uint8List(200));
    }
    final String copy = kill(at('db'), 'copy');
    await engine.close();
    final File first = logs(copy).first;
    final Uint8List bytes = first.readAsBytesSync();
    bytes[60] ^= 1;
    first.writeAsBytesSync(bytes);
    final int before = _descriptors();
    for (int i = 0; i < 200; i++) {
      await expectLater(
        LsmStorageEngine.open(directory: copy),
        throwsA(isA<CorruptionException>()),
      );
    }
    expect(_descriptors(), lessThan(before + 100));
  }, testOn: 'mac-os || linux');

  test('a lock file that cannot be opened stops the open', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.close();
    final File lock = File(p.join(at('db'), 'LOCK.flock'));
    NativeIo.instance!.chmod(lock.path, 0);
    // Root opens it anyway, and then there is nothing to test.
    if (await _canOpen(lock)) return;
    await expectLater(
      ReaxDB.open(path: at('db')),
      throwsA(isA<StorageException>()),
    );
    NativeIo.instance!.chmod(lock.path, 0x180);
    await (await ReaxDB.open(path: at('db'))).close();
  }, testOn: 'mac-os || linux');

  test('scanRanges shows one moment and releases its tables', () async {
    final LsmStorageEngine engine = await LsmStorageEngine.open(
      directory: at('ranges'),
    );
    KeyRange range(String name) => (start: _b('$name:'), end: _b('$name;'));
    for (int i = 0; i < 300; i++) {
      await engine.put(_b('a:$i'), _b('1'));
    }
    await engine.put(_b('b:x'), _b('1'));
    await engine.flush();
    await engine.put(_b('b:y'), _b('1'));

    final List<String> keys = <String>[];
    await for (final KeyValue pair in engine.scanRanges(<KeyRange>[
      range('a'),
      range('b'),
    ])) {
      keys.add(utf8.decode(pair.key));
      if (keys.length == 1) {
        await engine.writeBatch(<WriteOp>[
          WriteOp.delete(_b('b:x')),
          WriteOp.delete(_b('b:y')),
          WriteOp.put(_b('b:z'), _b('1')),
        ]);
        await engine.flush();
        await engine.compact();
      }
    }
    expect(keys, hasLength(302));
    expect(keys.skip(300), <String>['b:x', 'b:y']);

    // Stopped early, and never listened to.
    await engine.scanRanges(<KeyRange>[range('a'), range('b')]).first;
    engine.scanRanges(<KeyRange>[range('a')]);
    await engine.put(_b('a:0'), _b('2'));
    await engine.flush();
    await engine.compact();
    // Replaced tables are deleted once no read uses them.
    await Future<void>.delayed(const Duration(milliseconds: 300));
    final Iterable<FileSystemEntity> files = Directory(at('ranges'))
        .listSync(recursive: true)
        .where((FileSystemEntity e) => e.path.endsWith('.sst'));
    expect(files, hasLength(engine.stats.sstableCount));
    await engine.close();
  });

  test('a busy lock is reported whatever errno reads', () async {
    final NativeIo io = NativeIo.instance!;
    final File file = File(at('lock'))..createSync();
    final int holder = io.tryLockExclusive(file.path);
    expect(holder, isNonNegative);
    expect(io.tryLockExclusive(file.path), NativeIo.lockBusy);
    for (final int errno in <int>[-1, 0, 2, 4]) {
      expect(
        io.tryLockExclusive(file.path, readErrno: () => errno),
        NativeIo.lockBusy,
      );
    }
    io.unlock(holder);
    final int again = io.tryLockExclusive(file.path);
    expect(again, isNonNegative);
    io.unlock(again);
  }, testOn: 'mac-os || linux');
}

/// How many files this process has open. Asks for each number, because
/// listing `/dev/fd` fails on some machines.
int _descriptors() {
  final int Function(int, int) fcntl = DynamicLibrary.process()
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'fcntl',
      );
  const int getFlags = 1; // F_GETFD, on macOS and Linux.
  int open = 0;
  for (int fd = 0; fd < 8192; fd++) {
    if (fcntl(fd, getFlags) != -1) open++;
  }
  return open;
}

Future<bool> _canOpen(File file) async {
  try {
    await (await file.open()).close();
    return true;
  } on FileSystemException {
    return false;
  }
}
