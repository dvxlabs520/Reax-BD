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
          MaterialApp(home: Builder(builder: demo.builder)),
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
