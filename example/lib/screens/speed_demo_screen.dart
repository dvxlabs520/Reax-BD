import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';

import '../services/database_service.dart';
import '../widgets/action_button.dart';
import '../widgets/demo_scaffold.dart';

/// What reading from memory and writing in batches cost on this device.
class SpeedDemoScreen extends StatelessWidget {
  /// Creates the speed demo. Tests use fewer documents.
  const SpeedDemoScreen({super.key, this.documents = 20000});

  /// How many documents the measurements use.
  final int documents;

  static const String _snippet = '''
final db = await ReaxDB.open(path: path, keepInMemory: true);

// Many documents at once, saved together or not at all.
await db.putBatch({for (final p in products) 'product:\${p.id}': p.toJson()});

// No await: fine inside build().
final product = db.getSync<Map<String, dynamic>>('product:42');

for (final entry in db.scanPrefixSync<Map<String, dynamic>>('product:')) {
  total += entry.value['price'] as int;
}

final toys = await db.query('product').whereEquals('kind', 'toy').find();
''';

  @override
  Widget build(BuildContext context) {
    return DatabaseDemoScaffold(
      title: 'Speed',
      description:
          'With keepInMemory every value is also kept in memory, like a Hive '
          'box, and every write still goes to disk. Measure it here, on this '
          'device, with $documents documents.',
      snippet: _snippet,
      open: () async {
        await DatabaseService.delete('speed');
        return DatabaseService.open('speed', keepInMemory: true);
      },
      builder: (BuildContext context, ReaxDB db) =>
          _SpeedBody(db: db, documents: documents),
    );
  }
}

/// One thing that was measured.
class _Result {
  const _Result(this.what, this.count, this.microseconds, this.unit);

  final String what;
  final int count;
  final int microseconds;
  final String unit;
}

class _SpeedBody extends StatefulWidget {
  const _SpeedBody({required this.db, required this.documents});

  final ReaxDB db;
  final int documents;

  @override
  State<_SpeedBody> createState() => _SpeedBodyState();
}

class _SpeedBodyState extends State<_SpeedBody> {
  static const List<String> _kinds = <String>[
    'toy',
    'book',
    'tool',
    'food',
    'game',
  ];

  final List<_Result> _results = <_Result>[];
  bool _busy = false;
  Object? _error;

  /// Runs [action] and shows how long it took. It returns how many things
  /// it did.
  Future<void> _measure(
    String what,
    String unit,
    Future<int> Function() action,
  ) async {
    final Stopwatch watch = Stopwatch()..start();
    final int count = await action();
    watch.stop();
    if (!mounted) return;
    setState(
      () => _results.add(
        _Result(what, count, max(1, watch.elapsedMicroseconds), unit),
      ),
    );
    // Lets the result be painted before the next measurement.
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }

  Future<void> _run() async {
    if (_busy) return;
    final ReaxDB db = widget.db;
    final int documents = widget.documents;
    String key(int i) => 'product:${i.toString().padLeft(6, '0')}';
    setState(() {
      _busy = true;
      _error = null;
      _results.clear();
    });
    try {
      const int batchSize = 500;
      final List<Map<String, Object?>> batches = <Map<String, Object?>>[
        for (int from = 0; from < documents; from += batchSize)
          <String, Object?>{
            for (int i = from; i < min(documents, from + batchSize); i++)
              key(i): <String, Object?>{
                'id': i,
                'name': 'Product $i',
                'kind': _kinds[i % _kinds.length],
                'price': i % 1000,
              },
          },
      ];
      await _measure('putBatch, $batchSize at a time', 'documents', () async {
        for (final Map<String, Object?> batch in batches) {
          await db.putBatch(batch);
        }
        return documents;
      });
      final Random random = Random(1);
      final List<String> keys = <String>[
        for (int i = 0; i < documents; i++) key(random.nextInt(documents)),
      ];
      await _measure('getSync, in random order', 'reads', () async {
        for (final String key in keys) {
          db.getSync<Map<String, dynamic>>(key);
        }
        return keys.length;
      });
      await _measure('scanPrefixSync, every document', 'documents', () async {
        int seen = 0;
        for (final ReaxEntry<Map<String, dynamic>> entry
            in db.scanPrefixSync<Map<String, dynamic>>('product:')) {
          if (entry.value['price'] as int >= 0) seen++;
        }
        return seen;
      });
      await _measure('query, one document in five', 'results', () async {
        final List<Map<String, dynamic>> found = await db
            .query('product')
            .whereEquals('kind', 'toy')
            .find();
        return found.length;
      });
    } on ReaxDbException catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Align(
          alignment: Alignment.centerLeft,
          child: ActionButton(
            label: 'Measure',
            icon: Icons.speed_outlined,
            onPressed: _busy ? null : _run,
          ),
        ),
        const SizedBox(height: 8),
        if (kDebugMode)
          Text(
            'This is a debug build, which is several times slower. Use '
            '"flutter run --release" for real figures.',
            style: theme.textTheme.bodySmall,
          ),
        if (_error case final Object error) ErrorCard(error: error),
        for (final _Result result in _results)
          Card(
            margin: const EdgeInsets.only(top: 8),
            child: ListTile(
              title: Text(result.what),
              subtitle: Text(
                '${_grouped(result.count)} ${result.unit} in '
                '${(result.microseconds / 1000).toStringAsFixed(1)} ms',
              ),
              trailing: Text(
                '${_grouped(result.count * 1000000 ~/ result.microseconds)}/s',
                style: theme.textTheme.titleMedium,
              ),
            ),
          ),
      ],
    );
  }

  /// 1234567 as 1,234,567.
  static String _grouped(int number) => number.toString().replaceAllMapped(
    RegExp(r'\d(?=(\d{3})+$)'),
    (Match m) => '${m[0]},',
  );
}
