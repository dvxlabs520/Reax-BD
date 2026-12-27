/// Times common work and prints `name<TAB>microseconds` for each.
///
/// `compare.dart` runs it with the published version and with this code.
///
///     dart run timing.dart <group> <directory>
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:reaxdb_dart/reaxdb_dart.dart';

Future<void> main(List<String> arguments) async {
  final _Timing timing = _Timing(arguments[1]);
  await switch (arguments[0]) {
    'values' => timing.values(),
    'queries' => timing.queries(),
    'writes' => timing.writes(),
    'background' => timing.mode('background', background: true),
    'memory' => timing.mode('memory', memory: true),
    'encrypted' => timing.mode('encrypted', encrypted: true),
    final String group => throw ArgumentError.value(group, 'group'),
  };
  exit(0);
}

class _Timing {
  _Timing(this.directory);

  final String directory;

  Future<ReaxDB> _open(
    String name, {
    bool background = false,
    bool memory = false,
    bool encrypted = false,
    SyncMode sync = SyncMode.none,
  }) => ReaxDB.open(
    path: '$directory/$name',
    syncMode: sync,
    background: background,
    keepInMemory: memory,
    encryption: encrypted
        ? EncryptionConfig.aes256(key: Uint8List(32))
        : const EncryptionConfig.none(),
  );

  Future<void> _time(String name, Future<void> Function() body) async {
    final Stopwatch watch = Stopwatch()..start();
    await body();
    stdout.writeln('$name\t${watch.elapsedMicroseconds}');
  }

  static Map<String, dynamic> _document(int i) => <String, dynamic>{
    'email': 'user$i@example.com',
    'age': i % 90,
    'city': 'city${i % 200}',
    'tags': <String>['a', 'b'],
    'address': <String, dynamic>{'zip': '$i', 'street': 'Street $i'},
  };

  static Map<String, Object?> _documents(String collection, int count) =>
      <String, Object?>{
        for (int i = 0; i < count; i++) '$collection:$i': _document(i),
      };

  Future<void> values() async {
    ReaxDB db = await _open('values');
    await _time('put 20k', () async {
      for (int i = 0; i < 20000; i++) {
        await db.put('k$i', i);
      }
    });
    await _time('putBatch 30 x 1000', () async {
      for (int b = 0; b < 30; b++) {
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < 1000; i++) 'b$b-$i': 'value $i $b',
        });
      }
    });
    await _time('get 50k, cached', () async {
      for (int i = 0; i < 50000; i++) {
        await db.get<int>('k${i % 1000}');
      }
    });
    await _time('transaction 3k', () async {
      for (int i = 0; i < 3000; i++) {
        await db.transaction((ReaxTransaction tx) async {
          final int value = (await tx.get<int>('k$i'))!;
          await tx.put('k$i', value + 1);
        });
      }
    });
    await _time('compareAndSwap 3k', () async {
      for (int i = 0; i < 3000; i++) {
        await db.compareAndSwap<int>('counter', i == 0 ? null : i - 1, i);
      }
    });
    await _time('scan 50k', () async {
      await for (final ReaxEntry<Object?> _ in db.scan<Object?>()) {}
    });
    await _time('keys 50k', () async {
      await for (final String _ in db.keys()) {}
    });
    await _time('compact', () => db.compact());
    await db.close();
    db = await _open('values');
    await _time('get 10k, from disk', () async {
      for (int i = 0; i < 10000; i++) {
        await db.get<Object?>('b${i * 7 % 30}-${i * 13 % 1000}');
      }
    });
    await _time('export', () => db.exportTo('$directory/archive'));
    await _time('restore', () async {
      final ReaxDB copy = await ReaxDB.importFrom(
        archivePath: '$directory/archive',
        path: '$directory/restored',
        syncMode: SyncMode.none,
      );
      await copy.close();
    });
    await _time('delete 20k', () async {
      for (int i = 0; i < 20000; i++) {
        await db.delete('k$i');
      }
    });
    await db.close();
    await _time('open and close x20', () async {
      for (int i = 0; i < 20; i++) {
        final ReaxDB small = await _open('small');
        await small.put('a', i);
        await small.close();
      }
    });
  }

  Future<void> queries() async {
    const int count = 10000;
    ReaxDB db = await _open('queries');
    await db.putBatch(_documents('plain', count));
    await _time('createIndex, putBatch 10k', () async {
      await db.createIndex('users', <String>['email']);
      await db.createIndex('users', <String>['city']);
      await db.putBatch(_documents('users', count));
    });
    await db.compact();
    Future<void> reopen() async {
      await db.close();
      db = await _open('queries');
    }

    // Unique values, spread over the collection.
    List<String> emails(int from, int length) => <String>[
      for (int i = 0; i < length; i++)
        'user${(from * 37 + i * 13) % count}@example.com',
    ];
    await reopen();
    await _time('findOne, whereIn 200 values', () async {
      for (int i = 0; i < 20; i++) {
        await db.query('users').whereIn('email', emails(i, 200)).findOne();
      }
    });
    await _time('limit 10, whereIn 1000 values', () async {
      for (int i = 0; i < 5; i++) {
        await db
            .query('users')
            .whereIn('email', emails(i, 1000))
            .limit(10)
            .find();
      }
    });
    await _time('whereIn 200 values', () async {
      for (int i = 0; i < 20; i++) {
        await db.query('users').whereIn('email', emails(i, 200)).find();
      }
    });
    await _time('whereIn 5 values x300', () async {
      for (int i = 0; i < 300; i++) {
        await db.query('users').whereIn('email', emails(i, 5)).find();
      }
    });
    await _time('whereEquals, indexed x200', () async {
      for (int i = 0; i < 200; i++) {
        await db.query('users').whereEquals('city', 'city$i').find();
      }
    });
    await _time('whereEquals, no index x4', () async {
      for (int i = 0; i < 4; i++) {
        await db.query('plain').whereEquals('city', 'city$i').find();
      }
    });
    await _time('orderBy x3', () async {
      for (int i = 0; i < 3; i++) {
        await db.query('plain').orderBy('age').limit(20).find();
      }
    });
    await _time('aggregate x3', () async {
      for (int i = 0; i < 3; i++) {
        await db
            .query('plain')
            .aggregate(
              (AggregationBuilder a) => a
                ..avg('age')
                ..distinct('city'),
            )
            .executeAggregation();
      }
    });
    await _time('count x5', () async {
      for (int i = 0; i < 5; i++) {
        await db.query('plain').whereEquals('age', i).count();
      }
    });
    await reopen();
    await _time('update 10k, no index', () async {
      await db.query('plain').update(<String, dynamic>{'age': 5});
    });
    await reopen();
    await _time('update 10k, indexed', () async {
      await db.query('users').update(<String, dynamic>{'age': 5});
    });
    await _time('put 5k, indexed', () async {
      for (int i = 0; i < 5000; i++) {
        await db.put('users:$i', _document(i + 1));
      }
    });
    await _time('delete by query 10k', () async {
      await db.query('plain').whereEquals('age', 5).delete();
    });
    await db.close();
  }

  Future<void> writes() async {
    ReaxDB db = await _open('os', sync: SyncMode.os);
    await _time('put 5k, os', () async {
      for (int i = 0; i < 5000; i++) {
        await db.put('users:$i', _document(i));
      }
    });
    final Uint8List megabyte = Uint8List(1 << 20);
    // With the flush, because the maintenance the puts start may end in
    // either of them.
    await _time('put 40 x 1 MB and flush, os', () async {
      for (int i = 0; i < 40; i++) {
        await db.put('blob$i', megabyte);
      }
      await db.flush();
    });
    await db.close();
    db = await _open('none');
    await _time('put 60 x 1 MB, none', () async {
      for (int i = 0; i < 60; i++) {
        await db.put('blob${i % 5}', megabyte);
      }
    });
    final StreamSubscription<DatabaseChangeEvent> all = db
        .watch('*')
        .listen((_) {});
    await _time('put 10k, watched', () async {
      for (int i = 0; i < 10000; i++) {
        await db.put('users:$i', _document(i));
      }
    });
    await all.cancel();
    await _time(
      'importEntries 20k',
      () => db.importEntries(
        Stream<MapEntry<String, Object?>>.fromIterable(
          <MapEntry<String, Object?>>[
            for (int i = 0; i < 20000; i++) MapEntry<String, Object?>('i$i', i),
          ],
        ),
        skipExisting: true,
      ),
    );
    await db.close();
    db = await _open('full', sync: SyncMode.full);
    await _time('put 60, full', () async {
      for (int i = 0; i < 60; i++) {
        await db.put('users:$i', _document(i));
      }
    });
    await db.close();
  }

  /// The same short work in one of the modes a database can be opened in.
  Future<void> mode(
    String name, {
    bool background = false,
    bool memory = false,
    bool encrypted = false,
  }) async {
    // Encrypting in Dart costs far more than everything else here.
    final int count = encrypted ? 2000 : 10000;
    ReaxDB db = await _open(
      name,
      background: background,
      memory: memory,
      encrypted: encrypted,
    );
    await _time('$name, put $count', () async {
      for (int i = 0; i < count; i++) {
        await db.put('users:$i', _document(i));
      }
    });
    await _time('$name, get $count', () async {
      for (int i = 0; i < count; i++) {
        await db.get<Object?>('users:$i');
      }
    });
    await _time('$name, query x5', () async {
      for (int i = 0; i < 5; i++) {
        await db.query('users').whereEquals('city', 'city$i').find();
      }
    });
    await db.close();
    await _time('$name, open', () async {
      db = await _open(
        name,
        background: background,
        memory: memory,
        encrypted: encrypted,
      );
    });
    await _time('$name, update $count', () async {
      await db.query('users').update(<String, dynamic>{'age': 5});
    });
    await db.close();
  }
}
