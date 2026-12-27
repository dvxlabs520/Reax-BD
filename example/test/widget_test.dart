// Widget tests for the ReaxDB example.
//
// These cover the parts of the app that do not touch the file system. The
// database code the demos are built from is exercised in
// `database_service_test.dart`.

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_example/main.dart';
import 'package:reaxdb_example/widgets/code_block.dart';
import 'package:reaxdb_example/widgets/console_widget.dart';
import 'package:reaxdb_example/widgets/demo_scaffold.dart';
import 'package:reaxdb_example/widgets/stats_card.dart';

void main() {
  test('every demo has a name of its own and a summary', () {
    expect(demos, hasLength(13));
    expect(demos.map((Demo demo) => demo.title).toSet(), hasLength(13));
    for (final Demo demo in demos) {
      expect(demo.summary, isNotEmpty, reason: demo.title);
    }
    for (final DemoGroup group in DemoGroup.values) {
      expect(demos.where((Demo demo) => demo.group == group), isNotEmpty);
    }
  });

  group('ConsoleController', () {
    test('appends lines with a tone and clears them', () {
      final ConsoleController controller = ConsoleController();
      addTearDown(controller.dispose);

      controller.info('one');
      controller.success('two');
      controller.failure('three');

      expect(controller.value, hasLength(3));
      expect(controller.value.last.tone, LogTone.failure);

      controller.clear();
      expect(controller.value, isEmpty);
    });

    test('section separates groups with a blank line', () {
      final ConsoleController controller = ConsoleController();
      addTearDown(controller.dispose);

      controller.section('first');
      expect(controller.value, hasLength(1));

      controller.section('second');
      expect(controller.value, hasLength(3));
      expect(controller.value[1].text, isEmpty);
    });
  });

  group('shared widgets', () {
    testWidgets('ConsoleWidget renders lines and clears on demand', (
      WidgetTester tester,
    ) async {
      final ConsoleController controller = ConsoleController();
      addTearDown(controller.dispose);
      controller.success('write acknowledged');

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ConsoleWidget(controller: controller)),
        ),
      );

      expect(find.textContaining('write acknowledged'), findsOneWidget);

      await tester.tap(find.byTooltip('Clear output'));
      await tester.pump();

      expect(find.textContaining('write acknowledged'), findsNothing);
      expect(find.text('Run an action to see output here.'), findsOneWidget);
    });

    testWidgets('StatsCard shows every statistic', (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: StatsCard(
              title: 'Cache',
              stats: <Stat>[Stat('Hits', '12'), Stat('Misses', '3')],
            ),
          ),
        ),
      );

      expect(find.text('Cache'), findsOneWidget);
      expect(find.text('Hits'), findsOneWidget);
      expect(find.text('12'), findsOneWidget);
    });

    testWidgets('ErrorCard names the typed exception', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: ErrorCard(
              error: DatabaseLockedException('already open', path: '/tmp/db'),
            ),
          ),
        ),
      );

      expect(find.text('DatabaseLockedException'), findsOneWidget);
      expect(find.text('already open'), findsOneWidget);
    });

    testWidgets('a wide DemoScaffold has the code next to the demo', (
      WidgetTester tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        const MaterialApp(
          home: DemoScaffold(
            title: 'Iteration',
            description: 'Ordered iteration over the key space.',
            snippet: '// Every city\nfinal n = 42;',
            child: SizedBox.shrink(),
          ),
        ),
      );
      expect(find.text('Show the code'), findsNothing);
      expect(find.text('// Every city\nfinal n = 42;'), findsOneWidget);
    });

    testWidgets('CodeBlock copies its code', (WidgetTester tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (MethodCall call) async {
          if (call.method == 'Clipboard.setData') {
            copied =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: CodeBlock(code: "\nawait db.get('a');\n")),
        ),
      );
      await tester.tap(find.byTooltip('Copy the code'));
      await tester.pump();
      expect(copied, "await db.get('a');");
      expect(find.text('Code copied'), findsOneWidget);
    });

    testWidgets('DemoScaffold shows the description and the snippet', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: DemoScaffold(
            title: 'Iteration',
            description: 'Ordered iteration over the key space.',
            snippet: "await db.scanPrefix('city:');",
            child: SizedBox.shrink(),
          ),
        ),
      );

      expect(find.text('Iteration'), findsOneWidget);
      expect(
        find.text('Ordered iteration over the key space.'),
        findsOneWidget,
      );
      final Finder code = find.text("await db.scanPrefix('city:');");
      expect(code, findsNothing);
      await tester.tap(find.text('Show the code'));
      await tester.pumpAndSettle();
      expect(code, findsOneWidget);
      await tester.tap(find.text('Hide the code'));
      await tester.pumpAndSettle();
      expect(code, findsNothing);
    });
  });
}
