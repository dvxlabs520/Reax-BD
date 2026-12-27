// What people do that a demo has to survive: small screens and large text,
// resizing the window, tapping twice, and leaving before it is done.

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_example/main.dart';
import 'package:reaxdb_example/screens/background_demo_screen.dart';
import 'package:reaxdb_example/screens/live_query_demo_screen.dart';
import 'package:reaxdb_example/screens/transactions_demo_screen.dart';
import 'package:reaxdb_example/services/database_service.dart';
import 'package:reaxdb_example/theme.dart';
import 'package:reaxdb_example/widgets/demo_scaffold.dart';
import 'package:reaxdb_example/widgets/key_space.dart';

import 'support.dart';

/// Something to press in each demo that has a button.
const Map<String, List<String>> buttons = <String, List<String>>{
  'Typed collections': <String>['Hire someone', 'Clear'],
  'Live queries': <String>['Add contact', 'Add with a taken email'],
  'Iteration and scans': <String>['scanPrefix', 'aggregate'],
  'Expiring entries': <String>[
    'Session, 30s',
    'Read an expired key',
    'purgeExpired',
  ],
  'Speed': <String>['Measure'],
  'Look inside': <String>[
    'Write 200 entries',
    'Flush',
    'Compact',
    'Run a migration',
    'Delete all',
  ],
  'Transactions': <String>['Transfer 50', 'Ten at once', 'compareAndSwap'],
  'Backup and restore': <String>['Seed 100 notes', 'Export'],
  'Durability modes': <String>['Measure the three modes', 'Per-write override'],
};

void main() {
  useTemporaryDatabases();

  const Timeout patient = Timeout(Duration(minutes: 3));

  Future<void> open(WidgetTester tester, Demo demo) async {
    await tester.pumpWidget(
      MaterialApp(
        key: UniqueKey(),
        theme: exampleTheme(Brightness.light),
        home: Builder(builder: demo.builder),
      ),
    );
    await settleUntil(
      tester,
      () => !shows(find.byType(CircularProgressIndicator)),
    );
    await settle(tester, rounds: 10);
  }

  for (final (Size size, double textScale) in <(Size, double)>[
    (const Size(320, 568), 1),
    (const Size(320, 568), 2),
    (const Size(320, 568), 3),
    (const Size(844, 390), 1),
    (const Size(844, 390), 2),
    (const Size(390, 844), 2),
    (const Size(1000, 700), 2),
  ]) {
    testWidgets(
      timeout: patient,
      'everything fits in ${size.width} x ${size.height}, text x $textScale',
      (WidgetTester tester) async {
        screen(tester, size, textScale: textScale);
        for (final Demo demo in demos) {
          await open(tester, demo);
          expect(tester.takeException(), isNull, reason: demo.title);
          if (shows(find.byType(TextField))) {
            tester.view.viewInsets = const FakeViewPadding(bottom: 200);
            await settle(tester, rounds: 5);
            expect(tester.takeException(), isNull, reason: demo.title);
            tester.view.viewInsets = FakeViewPadding.zero;
            await settle(tester, rounds: 5);
          }
          if (shows(find.text('Show the code'))) {
            await press(tester, 'Show the code');
            await settle(tester, rounds: 15);
            expect(tester.takeException(), isNull, reason: demo.title);
          }
          await unmount(tester);
        }
      },
    );
  }

  testWidgets('an error with a long name fits', (WidgetTester tester) async {
    screen(tester, const Size(320, 568), textScale: 2);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            children: const <Widget>[
              ErrorCard(error: DatabaseLockedException('already open')),
            ],
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
  });

  buttons.forEach((String title, List<String> labels) {
    testWidgets(
      timeout: patient,
      'leaving "$title" in the middle of something, and coming back',
      (WidgetTester tester) async {
        phone(tester);
        final Demo demo = demos.firstWhere((Demo d) => d.title == title);
        for (final String label in labels) {
          for (final int rounds in <int>[0, 3]) {
            await open(tester, demo);
            await settle(tester, rounds: 20);
            await press(tester, label);
            await settle(tester, rounds: rounds);
            // The next [open] does not wait for this one to be closed.
            await tester.pumpWidget(const SizedBox.shrink());
            expect(tester.takeException(), isNull, reason: label);
          }
        }
        await open(tester, demo);
        expect(find.byType(ErrorCard), findsNothing);
        await unmount(tester);
      },
    );
  });

  testWidgets(
    timeout: patient,
    'the background demo can be left running and started again',
    (WidgetTester tester) async {
      phone(tester);
      for (int visit = 0; visit < 2; visit++) {
        await tester.pumpWidget(
          MaterialApp(
            key: UniqueKey(),
            home: const BackgroundDemoScreen(documents: 3000),
          ),
        );
        await tester.pump();
        await press(tester, 'In the UI isolate');
        if (visit == 0) await settle(tester, rounds: 3);
      }
      await settleUntil(
        tester,
        () =>
            shows(find.byType(ErrorCard)) ||
            shows(find.text('Longest wait between two frames')),
      );
      expect(find.byType(ErrorCard), findsNothing);
      await unmount(tester);
    },
  );

  testWidgets(timeout: patient, 'ten transfers at once all go through', (
    WidgetTester tester,
  ) async {
    phone(tester);
    await tester.pumpWidget(const MaterialApp(home: TransactionsDemoScreen()));
    await settleUntil(tester, () => shows(find.text('1500')));
    for (final String savings in <String>['1600', '1700', '1800']) {
      await settle(tester, rounds: 20);
      await press(tester, 'Ten at once');
      await settleUntil(tester, () => shows(find.text(savings)));
    }
    await press(tester, 'Ten at once');
    await settleUntil(tester, () => shows(find.text('1900')));
    await settle(tester, rounds: 10);
    await tester.ensureVisible(find.text('Ten at once'));
    await tester.pump();
    await tester.tap(find.text('Ten at once'));
    await tester.tap(find.text('Ten at once'));
    await settleUntil(tester, () => find.text('2000').evaluate().length == 2);
    // There is nothing left to transfer. Two taps at once are only one.
    await settle(tester, rounds: 10);
    await press(tester, 'Ten at once');
    await settleUntil(tester, () => shows(find.textContaining('Reset the')));
    expect(find.text('2000'), findsWidgets);
    expect(find.textContaining('Exception'), findsNothing);
    expect(find.textContaining('No update was lost'), findsWidgets);
    await unmount(tester);
  });

  testWidgets(timeout: patient, 'a contact can be added after deleting one', (
    WidgetTester tester,
  ) async {
    phone(tester);
    await tester.pumpWidget(const MaterialApp(home: LiveQueryDemoScreen()));
    await settleUntil(tester, () => shows(find.text('Add contact')));
    Future<void> contacts(int count) => settleUntil(
      tester,
      () => find.byTooltip('Delete').evaluate().length == count,
    );
    for (int i = 1; i <= 3; i++) {
      await settle(tester, rounds: 10);
      // The second tap is ignored while the first one is saving.
      await tester.tap(find.text('Add contact'));
      await tester.tap(find.text('Add contact'));
      await contacts(i);
    }
    await tester.tap(find.byTooltip('Delete').first);
    await contacts(2);
    await press(tester, 'Add contact');
    await contacts(3);
    expect(find.textContaining('Refused'), findsNothing);
    await unmount(tester);
  });

  group('resizing the window', () {
    testWidgets(timeout: patient, 'keeps what is open and half written', (
      WidgetTester tester,
    ) async {
      screen(tester, const Size(1400, 900));
      await tester.pumpWidget(const ReaxDBExampleApp());
      await tester.tap(find.text('Todo list').first);
      await settleUntil(tester, () => shows(find.byType(TextField)));
      await tester.enterText(find.byType(TextField), 'half written');
      for (final double width in <double>[1270, 940, 390, 940, 1000, 1400]) {
        tester.view.physicalSize = Size(width, 900);
        await settle(tester, rounds: 10);
        expect(find.text('half written'), findsOneWidget, reason: '$width');
        expect(tester.takeException(), isNull);
        // Without the list, there is a way back to it.
        expect(
          find.byType(BackButton),
          width < HomeScreen.wide ? findsOneWidget : findsNothing,
        );
      }
      tester.view.physicalSize = const Size(390, 900);
      await settle(tester, rounds: 5);
      await tester.tap(find.byType(BackButton));
      await settle(tester, rounds: 5);
      expect(find.text('Save a record'), findsOneWidget);
      await unmount(tester);
    });

    testWidgets(timeout: patient, 'the back gesture closes the demo', (
      WidgetTester tester,
    ) async {
      screen(tester, const Size(1400, 900));
      await tester.pumpWidget(const ReaxDBExampleApp());
      await tester.tap(find.text('Chat').first);
      await settleUntil(tester, () => shows(find.byType(TextField)));
      for (final double width in <double>[1400, 390]) {
        tester.view.physicalSize = Size(width, 900);
        await settle(tester, rounds: 5);
        await tester.binding.handlePopRoute();
        await settle(tester, rounds: 5);
        expect(find.text('Save a record'), findsOneWidget, reason: '$width');
        tester.view.physicalSize = const Size(1400, 900);
        await settle(tester, rounds: 5);
        await tester.tap(find.text('Chat').first);
        await settleUntil(tester, () => shows(find.byType(TextField)));
      }
      await unmount(tester);
    });

    testWidgets(timeout: patient, 'and scrolling keep the key space', (
      WidgetTester tester,
    ) async {
      phone(tester);
      await tester.pumpWidget(const ReaxDBExampleApp());
      await settleUntil(tester, () => shows(find.byType(AnimatedPositioned)));
      await tester.tap(find.text('Save a record'));
      await settleUntil(tester, () => shows(find.textContaining('Saved ')));
      await tester.ensureVisible(find.text('Chat'));
      await settle(tester, rounds: 5);
      tester.view.physicalSize = const Size(1400, 900);
      await settle(tester, rounds: 5);
      expect(find.textContaining('Saved '), findsOneWidget);
      expect(find.byType(AnimatedPositioned), findsNWidgets(6));
      await unmount(tester);
    });
  });

  testWidgets(
    timeout: patient,
    'leaving right after saving a record leaves six of them',
    (WidgetTester tester) async {
      phone(tester);
      for (int i = 0; i < 6; i++) {
        await tester.pumpWidget(ReaxDBExampleApp(key: UniqueKey()));
        await settleUntil(tester, () => shows(find.byType(AnimatedPositioned)));
        await settle(tester, rounds: 5);
        await tester.tap(find.text('Save a record'));
        await unmount(tester);
      }
      final int? records = await tester.runAsync(() async {
        final ReaxDB db = await DatabaseService.open('home');
        final int count = await db.keys().length;
        await db.close();
        return count;
      });
      expect(records, 6);
      expect(find.byType(KeySpace), findsNothing);
    },
  );

  testWidgets(timeout: patient, 'every button says what it is for', (
    WidgetTester tester,
  ) async {
    phone(tester);
    final SemanticsHandle semantics = tester.ensureSemantics();
    for (final Demo demo in demos) {
      await open(tester, demo);
      switch (demo.title) {
        case 'Live queries':
          await press(tester, 'Add contact');
        case 'Typed collections':
          await press(tester, 'Hire someone');
        case 'Key/value basics':
          await tester.tap(find.byTooltip('Insert sample entries'));
        case 'Todo list' || 'Chat':
          await tester.enterText(find.byType(TextField), 'Milk');
          await tester.testTextInput.receiveAction(TextInputAction.done);
      }
      await settle(tester, rounds: 60);
      await expectLater(
        tester,
        meetsGuideline(labeledTapTargetGuideline),
        reason: demo.title,
      );
      await unmount(tester);
    }
    semantics.dispose();
  });
}
