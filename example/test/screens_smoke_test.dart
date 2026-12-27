// Smoke tests that mount each demo screen against a real database in a
// temporary directory, exercising the open/build/dispose path end to end.

import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_example/main.dart';
import 'package:reaxdb_example/screens/background_demo_screen.dart';
import 'package:reaxdb_example/screens/backup_demo_screen.dart';
import 'package:reaxdb_example/screens/iteration_demo_screen.dart';
import 'package:reaxdb_example/screens/live_query_demo_screen.dart';
import 'package:reaxdb_example/screens/speed_demo_screen.dart';
import 'package:reaxdb_example/services/database_service.dart';
import 'package:reaxdb_example/services/database_turn.dart';
import 'package:reaxdb_example/theme.dart';
import 'package:reaxdb_example/widgets/key_space.dart';

/// Alternates fake-async frames with real event-loop turns so file I/O
/// started by a screen can finish while the widget tree keeps rendering.
Future<void> settle(WidgetTester tester, {int rounds = 400}) async {
  for (int i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
}

/// [settle] until [done] is true.
Future<void> settleUntil(WidgetTester tester, bool Function() done) async {
  for (int i = 0; i < 100 && !done(); i++) {
    await settle(tester, rounds: 20);
  }
  expect(done(), isTrue);
}

bool shows(Finder finder) => finder.evaluate().isNotEmpty;

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_example_screens');
    DatabaseService.documentsPath = () async => root.path;
    DatabaseTurn.reset();
  });

  tearDown(() async {
    await ReaxDB.closeAll();
    if (await root.exists()) await root.delete(recursive: true);
  });

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'the iteration demo runs every scan it offers',
    (WidgetTester tester) async {
      await tester.pumpWidget(const MaterialApp(home: IterationDemoScreen()));
      await settle(tester);

      for (final String label in <String>[
        'scanPrefix',
        'keys',
        'range',
        'reverse + limit',
        'aggregate',
      ]) {
        await tester.tap(find.widgetWithText(FilledButton, label));
        await settle(tester, rounds: 100);
        expect(tester.takeException(), isNull, reason: label);
      }

      expect(find.textContaining('city:london'), findsWidgets);
      expect(find.textContaining('Largest: london'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester, rounds: 50);
    },
  );

  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<void> unmount(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester, rounds: 50);
    expect(tester.takeException(), isNull);
  }

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'the live query demo updates its list and refuses a taken email',
    (WidgetTester tester) async {
      phone(tester);
      await tester.pumpWidget(const MaterialApp(home: LiveQueryDemoScreen()));
      await settleUntil(
        tester,
        () => shows(find.text('No contacts here yet.')),
      );

      await tester.tap(find.text('Add contact'));
      await settleUntil(tester, () => shows(find.text('Ana')));
      await tester.tap(find.text('Add contact'));
      await settleUntil(tester, () => shows(find.text('Bruno')));

      await tester.tap(find.text('Add with a taken email'));
      await settleUntil(
        tester,
        () => shows(find.textContaining('Refused: ana0@example.com')),
      );
      expect(find.text('Copy of Ana'), findsNothing);

      // Bruno is in Lisbon: out of the list until he is a favorite.
      await tester.tap(find.text('In Madrid or favorites'));
      await settleUntil(tester, () => !shows(find.text('Bruno')));
      expect(find.text('Ana'), findsOneWidget);
      await tester.tap(find.text('Everyone'));
      await settleUntil(tester, () => shows(find.text('Bruno')));
      await tester.tap(find.byTooltip('Add to favorites').last);
      await settleUntil(
        tester,
        () => shows(find.byTooltip('Remove from favorites')),
      );
      await tester.tap(find.text('In Madrid or favorites'));
      await settle(tester);
      expect(find.text('Bruno'), findsOneWidget);

      await tester.tap(find.byTooltip('Delete').first);
      await settleUntil(tester, () => !shows(find.text('Ana')));
      await unmount(tester);
    },
  );

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'the speed demo measures everything it lists',
    (WidgetTester tester) async {
      phone(tester);
      await tester.pumpWidget(
        const MaterialApp(home: SpeedDemoScreen(documents: 1000)),
      );
      await settleUntil(tester, () => shows(find.text('Measure')));
      await tester.ensureVisible(find.text('Measure'));
      await tester.tap(find.text('Measure'));
      await settleUntil(
        tester,
        () => shows(find.textContaining('200 results in')),
      );
      expect(find.textContaining('1,000 documents in'), findsNWidgets(2));
      expect(find.textContaining('1,000 reads in'), findsOneWidget);
      await unmount(tester);
    },
  );

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'the background demo runs both ways',
    (WidgetTester tester) async {
      phone(tester);
      await tester.pumpWidget(
        const MaterialApp(home: BackgroundDemoScreen(documents: 500)),
      );
      await tester.pump();
      for (final (String label, int results) in <(String, int)>[
        ('In the UI isolate', 1),
        ('In the background', 2),
      ]) {
        // Disabled while the previous run cleans up after itself.
        await settleUntil(
          tester,
          () =>
              tester
                  .widget<FilledButton>(
                    find.widgetWithText(FilledButton, label),
                  )
                  .onPressed !=
              null,
        );
        await tester.tap(find.widgetWithText(FilledButton, label));
        await settleUntil(
          tester,
          () =>
              find.text('Longest wait between two frames').evaluate().length ==
              results,
        );
        expect(tester.takeException(), isNull);
      }
      await unmount(tester);
    },
  );

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'the backup demo exports, restores and rejects a damaged copy',
    (WidgetTester tester) async {
      phone(tester);
      await tester.pumpWidget(const MaterialApp(home: BackupDemoScreen()));
      await settleUntil(tester, () => shows(find.text('Export')));
      for (final (String button, String result) in <(String, String)>[
        ('Seed 100 notes', '100 entries, 1 index'),
        ('Export', 'The whole database, in'),
        ('Restore, encrypted', 'Restored 100 entries'),
        ('Restore a damaged copy', 'Rejected before writing anything'),
      ]) {
        await tester.ensureVisible(find.text(button));
        await tester.tap(find.text(button));
        await settleUntil(tester, () => shows(find.textContaining(result)));
        await settle(tester, rounds: 20);
      }
      await unmount(tester);
    },
  );

  /// The keys shown by [KeySpace], from top to bottom.
  List<String> keysShown(WidgetTester tester) {
    final List<(double, String)> rows = <(double, String)>[
      for (final Element row
          in find
              .descendant(
                of: find.byType(KeySpace),
                matching: find.byType(AnimatedPositioned),
              )
              .evaluate())
        (
          (row.widget as AnimatedPositioned).top!,
          (row.widget.key! as ValueKey<String>).value,
        ),
    ]..sort((a, b) => a.$1.compareTo(b.$1));
    return <String>[for (final (_, String key) in rows) key];
  }

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'the catalogue saves records in order and keeps them',
    (WidgetTester tester) async {
      phone(tester);
      await tester.pumpWidget(const ReaxDBExampleApp());
      await settleUntil(tester, () => keysShown(tester).length == 6);

      // Enough to go around every record it knows.
      for (int i = 0; i < 12; i++) {
        final List<String> before = keysShown(tester);
        await tester.tap(find.text('Save a record'));
        await settleUntil(
          tester,
          () =>
              keysShown(tester).join() != before.join() &&
              tester
                      .widget<FilledButton>(find.byType(FilledButton))
                      .onPressed !=
                  null,
        );
        final List<String> keys = keysShown(tester);
        expect(keys, <String>[...keys]..sort());
        expect(keys, hasLength(6));
      }
      expect(find.textContaining(' ms'), findsOneWidget);
      final List<String> last = keysShown(tester);
      await unmount(tester);

      await tester.pumpWidget(const ReaxDBExampleApp());
      await settleUntil(tester, () => keysShown(tester).isNotEmpty);
      expect(keysShown(tester), last);
      await unmount(tester);
    },
  );

  testWidgets(
    timeout: const Timeout(Duration(minutes: 1)),
    'a phone opens each demo as a page, a wide window next to the list',
    (WidgetTester tester) async {
      phone(tester);
      await tester.pumpWidget(const ReaxDBExampleApp());
      await tester.dragUntilVisible(
        find.text('Chat'),
        find.byType(ListView),
        const Offset(0, -200),
      );
      await settle(tester, rounds: 40);
      await tester.tap(find.text('Chat'));
      await settleUntil(tester, () => shows(find.text('No messages yet.')));
      await tester.pageBack();
      await settle(tester, rounds: 60);
      expect(find.text('Small apps'), findsOneWidget);
      await unmount(tester);

      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1;
      await tester.pumpWidget(const ReaxDBExampleApp());
      await settle(tester, rounds: 40);
      expect(find.byType(KeySpace), findsOneWidget);
      // Away and straight back: the database of the first visit is still
      // closing when the second one asks for it.
      for (final String title in <String>[
        'Live queries',
        'Chat',
        'Live queries',
        'Key/value basics',
        'Todo list',
        'Key/value basics',
      ]) {
        await tester.tap(find.text(title).first);
        await settle(tester, rounds: 3);
      }
      await settleUntil(tester, () => shows(find.text('Put')));
      await tester.tap(find.text('Live queries').first);
      await settleUntil(
        tester,
        () => shows(find.text('No contacts here yet.')),
      );
      expect(find.text('Chat'), findsOneWidget);
      await tester.tap(find.text('ReaxDB example'));
      await settleUntil(tester, () => keysShown(tester).isNotEmpty);
      await unmount(tester);
    },
  );

  for (final Demo demo in demos) {
    testWidgets(
      timeout: const Timeout(Duration(minutes: 1)),
      '${demo.title} opens and closes cleanly',
      (WidgetTester tester) async {
        // A phone-sized surface: the demos have to fit without overflowing.
        tester.view.physicalSize = const Size(1170, 2532);
        tester.view.devicePixelRatio = 3;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            theme: exampleTheme(Brightness.dark),
            home: Builder(builder: demo.builder),
          ),
        );
        await settle(tester);

        expect(find.text(demo.title), findsWidgets);
        expect(
          find.byType(CircularProgressIndicator),
          findsNothing,
          reason: '${demo.title} never finished opening its database',
        );
        expect(tester.takeException(), isNull);

        // Unmount the screen: controllers are disposed and the database closed.
        await tester.pumpWidget(const SizedBox.shrink());
        await settle(tester, rounds: 50);
        expect(tester.takeException(), isNull);
      },
    );
  }
}
