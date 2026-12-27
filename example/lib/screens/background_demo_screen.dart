import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';

import '../services/database_service.dart';
import '../widgets/action_button.dart';
import '../widgets/demo_scaffold.dart';

/// The same heavy work with the engine in the UI isolate and in its own.
class BackgroundDemoScreen extends StatefulWidget {
  /// Creates the background demo. Tests use fewer documents.
  const BackgroundDemoScreen({super.key, this.documents = 20000});

  /// How many documents each run saves.
  final int documents;

  @override
  State<BackgroundDemoScreen> createState() => _BackgroundDemoScreenState();
}

class _BackgroundDemoScreenState extends State<BackgroundDemoScreen>
    with SingleTickerProviderStateMixin {
  static const String _snippet = '''
final db = await ReaxDB.open(
  path: path,
  background: true,   // the engine gets an isolate of its own
  keepInMemory: true, // optional: getSync keeps working
);
// Everything else stays the same.
''';

  late final Ticker _ticker;
  Duration _lastTick = Duration.zero;
  Duration _worst = Duration.zero;

  /// Turns with every frame, so a frozen UI can be seen too.
  final ValueNotifier<double> _turns = ValueNotifier<double>(0);

  /// The longest wait between two frames, with and without a background
  /// engine.
  final Map<bool, Duration> _results = <bool, Duration>{};
  Object? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((Duration elapsed) {
      final Duration wait = elapsed - _lastTick;
      if (_lastTick != Duration.zero && wait > _worst) _worst = wait;
      _lastTick = elapsed;
      _turns.value = elapsed.inMilliseconds / 1500;
    })..start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    _turns.dispose();
    super.dispose();
  }

  Future<void> _run({required bool background}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final String name = 'background_$background';
    try {
      await DatabaseService.alone(name, () async {
        await DatabaseService.delete(name);
        final ReaxDB db = await DatabaseService.open(
          name,
          background: background,
          encryption: EncryptionConfig.aes256(
            // A real app keeps its key in the Keychain or Keystore.
            key: Uint8List.fromList(List<int>.generate(32, (int i) => i)),
          ),
        );
        try {
          await db.createIndex('order', <String>['customer']);
          _worst = Duration.zero;
          await db.putBatch(<String, Object?>{
            for (int i = 0; i < widget.documents; i++)
              'order:${i.toString().padLeft(6, '0')}': <String, Object?>{
                'customer': 'customer ${i % 500}',
                'total': i,
              },
          });
          // The frame that was waiting, if any.
          await Future<void>.delayed(const Duration(milliseconds: 50));
          final Duration worst = _worst;
          if (mounted) setState(() => _results[background] = worst);
        } finally {
          await db.close();
          await DatabaseService.delete(name);
        }
      });
    } on ReaxDbException catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return DemoScaffold(
      title: 'Background engine',
      description:
          'Saves ${widget.documents} encrypted and indexed documents in one '
          'batch while something moves on the screen. Watch it stop, or not.',
      snippet: _snippet,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 16),
            child: Center(
              child: ValueListenableBuilder<double>(
                valueListenable: _turns,
                builder: (BuildContext context, double turns, Widget? child) =>
                    Transform.rotate(angle: turns * 6.283, child: child),
                child: const Icon(Icons.sync, size: 64),
              ),
            ),
          ),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              ActionButton(
                label: 'In the UI isolate',
                icon: Icons.hourglass_empty,
                tonal: true,
                onPressed: _busy ? null : () => _run(background: false),
              ),
              ActionButton(
                label: 'In the background',
                icon: Icons.bolt_outlined,
                onPressed: _busy ? null : () => _run(background: true),
              ),
            ],
          ),
          const SizedBox(height: 16),
          if (_error case final Object error) ErrorCard(error: error),
          for (final MapEntry<bool, Duration> result in _results.entries)
            Card(
              margin: const EdgeInsets.only(bottom: 8),
              child: ListTile(
                title: Text(
                  result.key ? 'In the background' : 'In the UI isolate',
                ),
                subtitle: const Text('Longest wait between two frames'),
                trailing: Text(
                  '${result.value.inMilliseconds} ms',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            ),
          if (kIsWeb)
            const Text(
              'A browser has no isolates, so here both options do the same.',
            )
          else
            Text(
              'A screen that never stutters gets a frame every 8 to 16 ms.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
        ],
      ),
    );
  }
}
