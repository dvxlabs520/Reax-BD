/// Defects found by the independent reviews of 2.7.1 before its release.
///
/// Most of them worked in 2.7.0: these tests keep the fixes of 2.7.1 from
/// costing anything that worked before.
@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_dart/reaxdb_dart_io.dart';
import 'package:reaxdb_dart/src/core/platform/native_io.dart';
import 'package:reaxdb_dart/src/core/storage/io_faults.dart';
import 'package:reaxdb_dart/src/core/wal/write_ahead_log.dart';
import 'package:test/test.dart';

/// `exportTo` of the real 2.0.0: seven entries and an index on users.city.
final Uint8List _archive200 = base64Decode(
  'UlhEQgABc3sic2NoZW1hVmVyc2lvbiI6MSwiZW50cnlDb3VudCI6NywiY3JlYXRlZEF0TX'
  'MiOjE3OTgzOTIxNTg2NTAsImluZGV4ZXMiOlt7ImNvbGxlY3Rpb24iOiJ1c2VycyIsImZp'
  'ZWxkcyI6WyJjaXR5Il19XX2bAQVieXRlcwYBAAYAAf8FbGF0ZXIMAQEA2MMsuwMAAAF4B2'
  '5vdGhpbmcDAQAABm51bWJlcgsBAAIqAAAAAAAAAAR0ZXh0BQEAAcOxB3VzZXJzOjEgAQAH'
  'eyJuYW1lIjoiQW5hIiwiY2l0eSI6IlF1aXRvIn0HdXNlcnM6Mh8BAAd7Im5hbWUiOiJMZW'
  '8iLCJjaXR5IjoiTGltYSJ9hmdIwDojBPSF9dMr9OnL3kD5hKNnaswdSeAS9GMBaX4=',
);

Uint8List _b(String text) => Uint8List.fromList(utf8.encode(text));

class _Output extends LogOutput {
  final List<String> messages = <String>[];
  bool closed = false;

  @override
  Future<void> write(
    LogLevel level,
    String message, {
    Map<String, dynamic>? metadata,
  }) async => messages.add(message);

  @override
  Future<void> close() async => closed = true;
}

class _SlowOutput extends LogOutput {
  @override
  Future<void> write(
    LogLevel level,
    String message, {
    Map<String, dynamic>? metadata,
  }) => Future<void>.delayed(const Duration(milliseconds: 2500));
}

class _StuckOutput extends LogOutput {
  @override
  Future<void> write(
    LogLevel level,
    String message, {
    Map<String, dynamic>? metadata,
  }) => Completer<void>().future;
}

void main() {
  late Directory root;

  setUp(() {
    // Resolved: the system's temporary directory is itself behind a link on
    // macOS.
    root = Directory(
      Directory.systemTemp
          .createTempSync('reaxdb_audit_271_')
          .resolveSymbolicLinksSync(),
    );
  });

  tearDown(() async {
    IoFaults.hook = null;
    await ReaxDB.closeAll();
    root.deleteSync(recursive: true);
  });

  String at(String name) => p.join(root.path, name);

  group('a log segment whose creation failed', () {
    String segment(int first) =>
        p.join(at('wal'), 'wal-${'$first'.padLeft(20, '0')}.wal');

    Future<List<String>> keysOf(WriteAheadLog wal) async => <String>[
      await for (final WalEntry e in wal.replay()) utf8.decode(e.key!),
    ];

    /// Entries 1 to 5 in one segment, next to the segment 4 that could be
    /// neither finished nor deleted.
    Future<void> build(int headerBytes) async {
      final WriteAheadLog wal = await WriteAheadLog.open(directory: at('wal'));
      for (int i = 1; i <= 5; i++) {
        await wal.append(WalEntry.put(_b('$i'), _b('v')));
      }
      await wal.close();
      final Uint8List header = File(segment(1)).readAsBytesSync();
      File(segment(4)).writeAsBytesSync(header.sublist(0, headerBytes));
    }

    for (final int headerBytes in <int>[0, 3, 6]) {
      test('hides no write ($headerBytes bytes)', () async {
        await build(headerBytes);
        List<String> expected = <String>['1', '2', '3', '4', '5'];
        for (int next = 6; next <= 8; next++) {
          final WriteAheadLog wal = await WriteAheadLog.open(
            directory: at('wal'),
          );
          expect(wal.lastSequenceNumber, next - 1);
          expect(await keysOf(wal), expected);
          expect(await wal.append(WalEntry.put(_b('$next'), _b('v'))), next);
          expected = <String>[...expected, '$next'];
          await wal.close();
        }
      });
    }

    test('does not count when it is followed by another', () async {
      await build(0);
      final WriteAheadLog wal = await WriteAheadLog.open(directory: at('wal'));
      await wal.append(WalEntry.put(_b('6'), _b('v')));
      await wal.close();
      // As if it could not be deleted then either.
      File(segment(4)).writeAsBytesSync(<int>[]);
      final WriteAheadLog again = await WriteAheadLog.open(
        directory: at('wal'),
      );
      expect(await keysOf(again), <String>['1', '2', '3', '4', '5', '6']);
      await again.close();
    });

    test('does not let a checkpoint delete newer writes', () async {
      await build(6);
      final WriteAheadLog wal = await WriteAheadLog.open(directory: at('wal'));
      await wal.checkpoint(4);
      await wal.close();
      final WriteAheadLog again = await WriteAheadLog.open(
        directory: at('wal'),
      );
      expect(await keysOf(again), <String>['5']);
      await again.close();
    });
  });

  test('an archive of ReaxDB 2.0.0 is restored', () async {
    final File archive = File(at('old.rxdb'))..writeAsBytesSync(_archive200);
    final ReaxDB db = await ReaxDB.importFrom(
      archivePath: archive.path,
      path: at('db'),
    );
    expect(await db.get<Object>('users:1'), <String, dynamic>{
      'name': 'Ana',
      'city': 'Quito',
    });
    expect(await db.get<String>('text'), 'ñ');
    expect(await db.get<int>('number'), 42);
    expect(await db.exists('nothing'), isTrue);
    expect(await db.get<Uint8List>('bytes'), <int>[0, 1, 255]);
    expect(await db.get<String>('later'), 'x');
    expect(db.listIndexes(), hasLength(1));
    expect(await db.query('users').whereEquals('city', 'Lima').count(), 1);
    await db.close();

    for (final int damaged in <int>[20, 200, _archive200.length - 1]) {
      final Uint8List bytes = Uint8List.fromList(_archive200);
      bytes[damaged] ^= 1;
      archive.writeAsBytesSync(bytes);
      await expectLater(
        ReaxDB.importFrom(archivePath: archive.path, path: at('damaged')),
        throwsA(isA<CorruptionException>()),
      );
    }
    archive.writeAsBytesSync(_archive200.sublist(0, 150));
    await expectLater(
      ReaxDB.importFrom(archivePath: archive.path, path: at('damaged')),
      throwsA(isA<CorruptionException>()),
    );
    expect(Directory(at('damaged')).existsSync(), isFalse);
  });

  for (final bool background in <bool>[false, true]) {
    group(background ? 'logging in background mode' : 'logging', () {
      Future<ReaxDB> open(LogOutput output) => ReaxDB.open(
        path: at('db'),
        background: background,
        logLevel: LogLevel.info,
        logOutputs: <LogOutput>[output],
      );

      test('a log file that fails does not hold up close or rekey', () async {
        final Completer<void> done = Completer<void>();
        final Stopwatch clock = Stopwatch()..start();
        // The usual setup of a Flutter app. The error of the log file itself
        // goes to the zone, as always.
        runZonedGuarded(() async {
          ReaxDB db = await open(FileLogOutput(at('missing/x.log')));
          await db.put('k', 1);
          db = await db.rekey(const EncryptionConfig.none());
          expect(await db.get<int>('k'), 1);
          await db.close();
          done.complete();
        }, (Object _, StackTrace _) {});
        await done.future.timeout(const Duration(seconds: 20));
        expect(clock.elapsed, lessThan(const Duration(seconds: 8)));
      });

      test('an output that never answers does not either', () async {
        // Only the caller's own wait for a record can take this long.
        final ReaxLogger logger = ReaxLogger(
          outputs: <LogOutput>[_StuckOutput()],
        );
        unawaited(logger.info('x'));
        await logger.close().timeout(const Duration(seconds: 8));
      });

      test('an output added later goes on after a rekey', () async {
        ReaxDB db = await open(_Output());
        final _Output added = _Output();
        db.logger.addOutput(added);
        db = await db.rekey(const EncryptionConfig.none());
        await db.logger.info('after the rekey');
        expect(added.messages, contains(contains('after the rekey')));
        expect(added.closed, isFalse);
        await db.close();
        expect(added.closed, isTrue);
      });

      test('a log file in the database directory survives a rekey', () async {
        final File file = File(p.join(at('db'), 'app.log'));
        file.parent.createSync();
        ReaxDB db = await open(FileLogOutput(file.path));
        await db.logger.info('before');
        db = await db.rekey(const EncryptionConfig.none());
        await db.logger.info('after');
        await db.close();
        expect(
          file.readAsStringSync(),
          allOf(contains('before'), contains('after')),
        );
        expect(root.listSync(), hasLength(1));
      });
    });
  }

  test('a restore through a link that a crash cut short is finished', () async {
    Directory(at('real')).createSync();
    Directory(at('app')).createSync();
    ReaxDB db = await ReaxDB.open(path: at('real/db'));
    await db.put('k', 1);
    await db.close();
    // Relative, and through another link.
    Link(at('real/alias')).createSync('db');
    Link(at('app/db')).createSync('../real/alias');
    Directory(
      at('real/db'),
    ).renameSync(at('real/db.replaced-1766000000000000'));

    db = await ReaxDB.open(path: at('app/db'));
    expect(await db.get<int>('k'), 1);
    await db.exportTo(at('copy.rxdb'));
    await db.close();
    expect(Directory(at('real')).listSync(followLinks: false), hasLength(2));

    db = await ReaxDB.importFrom(
      archivePath: at('copy.rxdb'),
      path: at('app/db'),
      overwrite: true,
    );
    expect(await db.get<int>('k'), 1);
    await db.close();
    expect(FileSystemEntity.isLinkSync(at('app/db')), isTrue);
  }, testOn: 'mac-os || linux');

  test('a leftover that cannot be deleted does not stop the open', () async {
    ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.put('k', 1);
    await db.close();
    final int old = DateTime.now()
        .subtract(const Duration(days: 2))
        .microsecondsSinceEpoch;
    final Directory leftover = Directory('${at('db')}.importing-$old')
      ..createSync();
    File(p.join(leftover.path, 'x')).writeAsStringSync('x');
    NativeIo.instance!.chmod(leftover.path, 0x16D); // r-xr-xr-x
    try {
      db = await ReaxDB.open(path: at('db'));
      expect(await db.get<int>('k'), 1);
      await db.close();
    } finally {
      NativeIo.instance!.chmod(leftover.path, 0x1ED);
    }
    await (await ReaxDB.open(path: at('db'))).close();
    expect(leftover.existsSync(), isFalse);
  }, testOn: 'mac-os || linux');

  test('importEntries takes a later value when the first fails', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    final ImportReport report = await db.importEntries(
      Stream<MapEntry<String, Object?>>.fromIterable(
        <MapEntry<String, Object?>>[
          MapEntry<String, Object?>('k', Object()),
          const MapEntry<String, Object?>('k', 'good'),
          const MapEntry<String, Object?>('k', 'late'),
        ],
      ),
      skipExisting: true,
    );
    expect(await db.get<String>('k'), 'good');
    expect((report.imported, report.skipped, report.failed), (1, 1, 1));
  });

  test('a transaction tells its watchers, and only them', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'), background: true);
    final List<String> seen = <String>[];
    final StreamSubscription<DatabaseChangeEvent> subscription = db
        .watchKey('a')
        .listen((DatabaseChangeEvent e) => seen.add('${e.type.name} ${e.key}'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await db.transaction((ReaxTransaction tx) async {
      await tx.put('a', 1);
      await tx.put('b', 1);
    });
    await db.transaction((ReaxTransaction tx) => tx.delete('a'));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(seen, <String>['put a', 'delete a']);
    await subscription.cancel();
  });

  test('an invalid value fails the transaction, awaited or not', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await expectLater(
      db.transaction((ReaxTransaction tx) async {
        await tx.put('a', 1);
        unawaited(tx.put('b', Object()));
      }),
      throwsA(isA<SerializationException>()),
    );
    expect(await db.get<int>('a'), isNull);
  });

  test('a transaction that logs does not block a rekey', () async {
    final File file = File(p.join(at('db'), 'app.log'));
    file.parent.createSync();
    ReaxDB db = await ReaxDB.open(
      path: at('db'),
      background: true,
      logLevel: LogLevel.info,
      logOutputs: <LogOutput>[FileLogOutput(file.path)],
    );
    final Completer<void> started = Completer<void>();
    final ReaxDB old = db;
    final Future<void> transaction = db.transaction((ReaxTransaction tx) async {
      await tx.put('a', 1);
      started.complete();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await old.logger.info('from the transaction');
      await tx.put('b', 2);
    });
    await started.future;
    final Future<ReaxDB> rekeyed = db.rekey(const EncryptionConfig.none());
    await transaction.timeout(const Duration(seconds: 10));
    db = await rekeyed.timeout(const Duration(seconds: 10));
    expect(await db.get<int>('b'), 2);
    await db.close();
    expect(file.readAsStringSync(), contains('from the transaction'));
  });

  test('close does not wait for a log output that never answers', () async {
    final ReaxDB db = await ReaxDB.open(
      path: at('db'),
      logLevel: LogLevel.info,
      logOutputs: <LogOutput>[],
    );
    db.logger.addOutput(_StuckOutput());
    await db.close().timeout(const Duration(seconds: 20));
  });

  test('close waits for a slow log output', () async {
    final File file = File(at('app.log'));
    final ReaxDB db = await ReaxDB.open(
      path: at('db'),
      logLevel: LogLevel.info,
      logOutputs: <LogOutput>[],
    );
    db.logger
      ..addOutput(_SlowOutput())
      ..addOutput(FileLogOutput(file.path));
    await db.close();
    expect(file.readAsStringSync(), contains('Database closed'));
  });

  test('a query that stops early loads few documents', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.createIndex('u', <String>['email']);
    await db.putBatch(<String, Object?>{
      for (int i = 0; i < 1000; i++) 'u:$i': <String, dynamic>{'email': '$i'},
    });
    await db.close();
    final ReaxDB again = await ReaxDB.open(path: at('db'));
    final List<String> emails = <String>[for (int i = 0; i < 200; i++) '$i'];
    final int before = again.cacheStats.misses;
    await again.query('u').whereIn('email', emails).findOne();
    expect(again.cacheStats.misses - before, 1);
    expect(
      await again.query('u').whereIn('email', emails).limit(150).find(),
      hasLength(150),
    );
    // Values out of order, repeated, and absent.
    expect(
      <Object?>[
        for (final Map<String, dynamic> d
            in await again
                .query('u')
                .whereIn('email', <String>['9', 'none', '3', '9', '500'])
                .limit(10)
                .find())
          d['email'],
      ],
      <String>['9', '3', '500'],
    );
    await again.close();
  });

  test('query.update reads each document once', () async {
    final ReaxDB db = await ReaxDB.open(path: at('db'));
    await db.put('u:1', <String, dynamic>{
      'n': 1,
    }, ttl: const Duration(days: 1));
    await db.put('u:2', <String, dynamic>{'n': 1});
    expect(await db.query('u').update(<String, dynamic>{'n': 2}), 2);
    final List<ReaxEntry<Object?>> entries = await db
        .scanPrefix<Object?>('u:')
        .toList();
    expect(entries.first.expiresAt, isNotNull);
    expect(entries.last.expiresAt, isNull);
    for (final ReaxEntry<Object?> e in entries) {
      expect(e.value, <String, dynamic>{'n': 2});
    }
    await db.close();
  });

  for (final SyncMode mode in SyncMode.values) {
    test('a kill during a flush keeps the newest values ($mode)', () async {
      final ReaxDB db = await ReaxDB.open(path: at('db'), syncMode: mode);
      await db.put('k', 'old');
      await db.put('gone', 'x');
      await db.put('big', 'v' * 70000); // Past the buffer: in the log.
      await db.transaction((ReaxTransaction tx) async {
        await tx.put('k', 'new');
        await tx.put('t', 'new');
      });
      await db.delete('gone');
      // Killed at every step between the new table and the end of the flush.
      int copies = 0;
      bool installed = false;
      IoFaults.hook = (IoOp op, String path, int length) {
        if (op == IoOp.manifestRename) installed = true;
        if (installed) {
          final Directory to = Directory(at('copy${copies++}'));
          for (final File f in Directory(
            at('db'),
          ).listSync(recursive: true).whereType<File>()) {
            if (p.basename(f.path).startsWith('LOCK')) continue;
            final String name = p.relative(f.path, from: at('db'));
            File(p.join(to.path, name)).createSync(recursive: true);
            f.copySync(p.join(to.path, name));
          }
        }
        return null;
      };
      await db.flush();
      IoFaults.hook = null;
      await db.close();
      expect(copies, greaterThan(1));
      for (int i = 0; i < copies; i++) {
        final ReaxDB copy = await ReaxDB.open(path: at('copy$i'));
        expect(await copy.get<String>('k'), 'new', reason: 'copy $i');
        expect(await copy.get<String>('t'), 'new', reason: 'copy $i');
        expect(await copy.get<String>('gone'), isNull, reason: 'copy $i');
        await copy.close();
      }
    });
  }
}
