import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';

import '../services/database_service.dart';
import '../services/database_turn.dart';
import '../theme.dart';
import 'demo_scaffold.dart';

/// A real database at the top of the catalogue: every record saved here
/// glides to its place, because ReaxDB keeps its keys in order.
class KeySpace extends StatefulWidget {
  /// Creates the live key space.
  const KeySpace({super.key});

  @override
  State<KeySpace> createState() => _KeySpaceState();
}

class _KeySpaceState extends State<KeySpace> {
  static const int _visible = 6;
  static const double _rowHeight = 44;

  /// What the button saves, in this order, over and over.
  static const List<(String, String)> _records = <(String, String)>[
    ('user:ana', 'Ana, Madrid'),
    ('order:1042', '3 items, 48.50'),
    ('note:packing', 'Boots, map, water'),
    ('user:kofi', 'Kofi, Accra'),
    ('order:1007', '1 item, 12.00'),
    ('city:lima', 'Peru, 10 million'),
    ('note:books', 'Return on Friday'),
    ('user:elena', 'Elena, Paris'),
    ('city:oslo', 'Norway, 700 thousand'),
    ('order:1025', '2 items, 31.90'),
  ];

  ReaxDB? _db;
  Future<DatabaseTurn>? _turn;
  Object? _error;
  List<ReaxEntry<Map<String, dynamic>>> _rows =
      <ReaxEntry<Map<String, dynamic>>>[];
  String? _fresh;
  int? _microseconds;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _open();
  }

  Future<void> _open() async {
    final DatabaseTurn turn = await (_turn = DatabaseTurn.take('home'));
    if (!mounted) return turn.end();
    try {
      final ReaxDB db = await DatabaseService.open('home', keepInMemory: true);
      if (!mounted) return turn.end(db.close());
      _db = db;
      if (db.scanSync<Object?>(limit: 1).isEmpty) {
        await db.putBatch(<String, Object?>{
          for (int i = 0; i < _visible; i++) _records[i].$1: _record(i),
        });
      }
      // An earlier version of the example could leave more than it shows.
      final List<ReaxEntry<Map<String, dynamic>>> rows =
          db.scanSync<Map<String, dynamic>>().toList()
            ..sort((a, b) => _turnOf(b).compareTo(_turnOf(a)));
      if (rows.length > _visible) {
        await db.deleteBatch(<String>[
          for (final ReaxEntry<Map<String, dynamic>> row in rows.skip(_visible))
            row.key,
        ]);
      }
      if (mounted) setState(_read);
    } on DatabaseClosedException {
      // The page was left before it was ready.
    } catch (error) {
      if (_db == null) turn.end();
      if (mounted) setState(() => _error = error);
    }
  }

  static Map<String, Object?> _record(int turn) => <String, Object?>{
    'text': _records[turn % _records.length].$2,
    'turn': turn,
  };

  static int _turnOf(ReaxEntry<Map<String, dynamic>> row) =>
      row.value['turn'] as int;

  /// Reads the records there are, already in order.
  void _read() => _rows = _db!.scanSync<Map<String, dynamic>>().toList();

  Future<void> _save() async {
    if (_saving) return;
    final ReaxDB db = _db!;
    setState(() => _saving = true);
    try {
      final List<ReaxEntry<Map<String, dynamic>>> oldestFirst =
          <ReaxEntry<Map<String, dynamic>>>[..._rows]
            ..sort((a, b) => _turnOf(a).compareTo(_turnOf(b)));
      final int turn = oldestFirst.isEmpty ? 0 : _turnOf(oldestFirst.last) + 1;
      final String key = _records[turn % _records.length].$1;
      final Stopwatch watch = Stopwatch()..start();
      // Saves it and lets go of the oldest one, both or none.
      await db.transaction((ReaxTransaction tx) async {
        await tx.put(key, _record(turn));
        for (int i = 0; i <= _rows.length - _visible; i++) {
          if (oldestFirst[i].key != key) await tx.delete(oldestFirst[i].key);
        }
      });
      watch.stop();
      if (!mounted) return;
      setState(() {
        _fresh = key;
        _microseconds = watch.elapsedMicroseconds;
        _read();
      });
    } on ReaxDbException catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  void dispose() {
    final ReaxDB? db = _db;
    if (db != null) _turn?.then((DatabaseTurn turn) => turn.end(db.close()));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Object? error = _error;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          'Save in any order,\nread it sorted',
          style: theme.textTheme.headlineMedium,
        ),
        const SizedBox(height: 8),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Text(
            'This is a ReaxDB database on your device. Save a record and it '
            'takes its place among the others. They are still here the next '
            'time you open the app.',
            style: theme.textTheme.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(height: 20),
        if (error != null)
          ErrorCard(error: error)
        else ...<Widget>[
          _table(context),
          const SizedBox(height: 16),
          Wrap(
            spacing: 16,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              FilledButton(
                onPressed: _db == null || _saving ? null : _save,
                child: const Text('Save a record'),
              ),
              if (_microseconds case final int microseconds)
                Text(
                  'Saved $_fresh in '
                  '${(microseconds / 1000).toStringAsFixed(2)} ms',
                  style: theme.textTheme.bodyMedium,
                ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _table(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final Duration glide = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 420);
    return Container(
      height: _visible * _rowHeight + 16,
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          for (final (int i, ReaxEntry<Map<String, dynamic>> row)
              in _rows.indexed)
            AnimatedPositioned(
              key: ValueKey<String>(row.key),
              duration: glide,
              curve: Curves.easeOutCubic,
              left: 0,
              right: 0,
              top: i * _rowHeight,
              height: _rowHeight,
              child: _KeyRow(
                name: row.key,
                text: row.value['text'] as String,
                fresh: row.key == _fresh,
                glide: glide,
              ),
            ),
        ],
      ),
    );
  }
}

/// One record: its key, then its value. Yellow when it was just saved.
class _KeyRow extends StatelessWidget {
  const _KeyRow({
    required this.name,
    required this.text,
    required this.fresh,
    required this.glide,
  });

  final String name;
  final String text;
  final bool fresh;
  final Duration glide;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ExampleColors colors = ExampleColors.of(context);
    final Color ink = fresh ? colors.onFresh : theme.colorScheme.onSurface;
    return AnimatedContainer(
      duration: glide,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        color: fresh ? colors.fresh : colors.fresh.withValues(alpha: 0),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            flex: 5,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: monoFont, fontSize: 14, color: ink),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 6,
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: fresh
                    ? colors.onFresh
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
