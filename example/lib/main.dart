import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'screens/background_demo_screen.dart';
import 'screens/backup_demo_screen.dart';
import 'screens/chat_demo_screen.dart';
import 'screens/collection_demo_screen.dart';
import 'screens/durability_demo_screen.dart';
import 'screens/iteration_demo_screen.dart';
import 'screens/live_query_demo_screen.dart';
import 'screens/overview_screen.dart';
import 'screens/simple_demo_screen.dart';
import 'screens/speed_demo_screen.dart';
import 'screens/todo_demo_screen.dart';
import 'screens/transactions_demo_screen.dart';
import 'screens/ttl_demo_screen.dart';
import 'theme.dart';
import 'widgets/demo_scaffold.dart';
import 'widgets/key_space.dart';

void main() {
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(<String>[
      'Roboto Mono',
    ], await rootBundle.loadString('assets/fonts/LICENSE'));
  });
  runApp(const ReaxDBExampleApp());
}

/// The example application: a catalogue of small, self-contained demos, one
/// per ReaxDB feature.
class ReaxDBExampleApp extends StatelessWidget {
  /// Creates the example app.
  const ReaxDBExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ReaxDB Example',
      debugShowCheckedModeBanner: false,
      theme: exampleTheme(Brightness.light),
      darkTheme: exampleTheme(Brightness.dark),
      home: const HomeScreen(),
    );
  }
}

/// The parts of the catalogue.
enum DemoGroup {
  /// Storing and finding data.
  store('Store and find'),

  /// Doing it quickly.
  speed('Go fast'),

  /// Not losing it.
  safety('Keep it safe'),

  /// All of it together.
  apps('Small apps');

  const DemoGroup(this.title);

  /// Heading of the part.
  final String title;
}

/// One entry of the demo catalogue.
@immutable
class Demo {
  /// Creates a catalogue entry.
  const Demo({
    required this.group,
    required this.title,
    required this.summary,
    required this.icon,
    required this.builder,
  });

  /// The part of the catalogue it belongs to.
  final DemoGroup group;

  /// Name of the demo.
  final String title;

  /// One sentence describing what it shows.
  final String summary;

  /// Icon shown in the catalogue.
  final IconData icon;

  /// Builds the demo screen.
  final WidgetBuilder builder;
}

/// The demos this example ships with, in the order they are listed.
final List<Demo> demos = <Demo>[
  Demo(
    group: DemoGroup.store,
    title: 'Key/value basics',
    summary: 'The small API: put, get, delete and pattern queries.',
    icon: Icons.widgets_outlined,
    builder: (_) => const SimpleDemoScreen(),
  ),
  Demo(
    group: DemoGroup.store,
    title: 'Typed collections',
    summary:
        'Store a Dart class without code generation, index it and query it.',
    icon: Icons.category_outlined,
    builder: (_) => const CollectionDemoScreen(),
  ),
  Demo(
    group: DemoGroup.store,
    title: 'Live queries',
    summary:
        'A list that updates itself, with "or" conditions and an email that '
        'cannot be repeated.',
    icon: Icons.bolt_outlined,
    builder: (_) => const LiveQueryDemoScreen(),
  ),
  Demo(
    group: DemoGroup.store,
    title: 'Iteration and scans',
    summary: 'Ordered iteration over the key space: prefixes, ranges, limits.',
    icon: Icons.list_alt_outlined,
    builder: (_) => const IterationDemoScreen(),
  ),
  Demo(
    group: DemoGroup.store,
    title: 'Expiring entries',
    summary: 'Entries that expire on their own, and reclaiming their space.',
    icon: Icons.timer_outlined,
    builder: (_) => const TtlDemoScreen(),
  ),
  Demo(
    group: DemoGroup.speed,
    title: 'Speed',
    summary: 'Batches, reads and queries, measured on this device.',
    icon: Icons.speed_outlined,
    builder: (_) => const SpeedDemoScreen(),
  ),
  Demo(
    group: DemoGroup.speed,
    title: 'Background engine',
    summary:
        'The same heavy work with and without an isolate of its own, and '
        'what the screen notices.',
    icon: Icons.sync_outlined,
    builder: (_) => const BackgroundDemoScreen(),
  ),
  Demo(
    group: DemoGroup.speed,
    title: 'Look inside',
    summary:
        'What the database is doing: cache and storage statistics, '
        'maintenance and a schema migration.',
    icon: Icons.dashboard_outlined,
    builder: (_) => const OverviewScreen(),
  ),
  Demo(
    group: DemoGroup.safety,
    title: 'Transactions',
    summary: 'An atomic transfer, a rollback, and a compare-and-swap.',
    icon: Icons.swap_horiz_outlined,
    builder: (_) => const TransactionsDemoScreen(),
  ),
  Demo(
    group: DemoGroup.safety,
    title: 'Backup and restore',
    summary:
        'Export a snapshot, restore it into an encrypted database, and see '
        'the checksum reject a damaged archive.',
    icon: Icons.backup_outlined,
    builder: (_) => const BackupDemoScreen(),
  ),
  Demo(
    group: DemoGroup.safety,
    title: 'Durability modes',
    summary: 'What each SyncMode costs, measured on this device.',
    icon: Icons.save_outlined,
    builder: (_) => const DurabilityDemoScreen(),
  ),
  Demo(
    group: DemoGroup.apps,
    title: 'Todo list',
    summary: 'A small app built on prefix scans and change streams.',
    icon: Icons.checklist_outlined,
    builder: (_) => const TodoDemoScreen(),
  ),
  Demo(
    group: DemoGroup.apps,
    title: 'Chat',
    summary: 'An append-only log rendered live from a change stream.',
    icon: Icons.forum_outlined,
    builder: (_) => const ChatDemoScreen(),
  ),
];

/// The catalogue of demos.
///
/// On a wide window the list stays on the left and the demo opens next to
/// it. On a phone each demo is a page of its own. A demo stays open, as it
/// is, when the window changes from one to the other.
class HomeScreen extends StatefulWidget {
  /// Creates the catalogue screen.
  const HomeScreen({super.key});

  /// The width from which the list and a demo fit side by side.
  static const double wide = 960;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// The demo open next to the list, on a wide window.
  Demo? _selected;

  /// Keeps the key space as it is when the window changes its layout.
  final GlobalKey _keySpace = GlobalKey();

  void _back() => setState(() => _selected = null);

  @override
  Widget build(BuildContext context) {
    final bool wide = MediaQuery.sizeOf(context).width >= HomeScreen.wide;
    final bool alone = !wide && _selected != null;
    return PopScope(
      // Going back closes the demo before it leaves the app.
      canPop: _selected == null,
      onPopInvokedWithResult: (bool popped, _) {
        if (!popped) _back();
      },
      child: wide || alone ? _panes(context, list: wide) : _narrow(context),
    );
  }

  Widget _narrow(BuildContext context) => Scaffold(
    body: SafeArea(
      bottom: false,
      // Not a ListView, which would close the database of the key space as
      // soon as it is out of sight.
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 32),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            const _Title(),
            const SizedBox(height: 24),
            KeySpace(key: _keySpace),
            const SizedBox(height: 16),
            for (final DemoGroup group in DemoGroup.values) ...<Widget>[
              _GroupTitle(group.title),
              Card(
                clipBehavior: Clip.antiAlias,
                child: Column(
                  children: <Widget>[
                    for (final Demo demo in demos)
                      if (demo.group == group)
                        _DemoTile(
                          demo: demo,
                          onTap: () => Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: demo.builder),
                          ),
                        ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    ),
  );

  /// The list, if there is room for it, and what is open next to it.
  Widget _panes(BuildContext context, {required bool list}) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final Demo? selected = _selected;
    return Scaffold(
      backgroundColor: scheme.surfaceContainer,
      body: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (list)
            SizedBox(
              width: 280,
              child: SafeArea(
                right: false,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(12, 20, 12, 24),
                  children: <Widget>[
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: _back,
                        child: const _Title(),
                      ),
                    ),
                    for (final DemoGroup group in DemoGroup.values) ...<Widget>[
                      _GroupTitle(group.title),
                      for (final Demo demo in demos)
                        if (demo.group == group)
                          Material(
                            type: MaterialType.transparency,
                            child: ListTile(
                              dense: true,
                              visualDensity: const VisualDensity(vertical: -2),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              horizontalTitleGap: 12,
                              minLeadingWidth: 20,
                              leading: Icon(demo.icon, size: 20),
                              title: Text(
                                demo.title,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                              selected: demo == selected,
                              selectedColor: scheme.onPrimaryContainer,
                              selectedTileColor: scheme.primaryContainer,
                              onTap: () => setState(() => _selected = demo),
                            ),
                          ),
                    ],
                  ],
                ),
              ),
            ),
          Expanded(
            // The same one with and without the list before it.
            key: const ValueKey<String>('open'),
            child: ColoredBox(
              color: scheme.surface,
              // Messages of a demo stay on its side of the window.
              child: ScaffoldMessenger(
                child: selected == null
                    ? Scaffold(
                        body: SingleChildScrollView(
                          padding: const EdgeInsets.fromLTRB(40, 56, 40, 40),
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: SizedBox(
                              width: 640,
                              child: KeySpace(key: _keySpace),
                            ),
                          ),
                        ),
                      )
                    : KeyedSubtree(
                        key: ValueKey<String>(selected.title),
                        child: DemoBack(
                          onBack: list ? null : _back,
                          child: Builder(builder: selected.builder),
                        ),
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// The name of the app.
class _Title extends StatelessWidget {
  const _Title();

  @override
  Widget build(BuildContext context) => Text(
    'ReaxDB example',
    style: Theme.of(context).textTheme.titleMedium
        ?.copyWith(color: Theme.of(context).colorScheme.primary),
  );
}

/// The heading of a part of the catalogue.
class _GroupTitle extends StatelessWidget {
  const _GroupTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 20, 12, 6),
    child: Text(
      text,
      style: Theme.of(context).textTheme.titleSmall
          ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
    ),
  );
}

/// A demo in the list of a phone.
class _DemoTile extends StatelessWidget {
  const _DemoTile({required this.demo, required this.onTap});

  final Demo demo;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return ListTile(
      contentPadding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      leading: Icon(demo.icon, color: theme.colorScheme.primary),
      title: Text(demo.title, style: theme.textTheme.titleMedium),
      subtitle: Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(demo.summary),
      ),
      onTap: onTap,
    );
  }
}
