// Takes the screenshots of the READMEs. Not part of the tests: run it from
// this folder with
//
//   flutter test tool/screenshots_test.dart
//
// and look for them in build/screenshots.

// ignore_for_file: invalid_use_of_visible_for_testing_member

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_example/main.dart';
import 'package:reaxdb_example/services/database_service.dart';
import 'package:reaxdb_example/services/database_turn.dart';

const Size phone = Size(390, 844);
const Size desktop = Size(1280, 800);

/// Lets the database and the animations get on with it.
Future<void> settle(WidgetTester tester, [int rounds = 60]) async {
  for (int i = 0; i < rounds; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
  }
}

Future<void> loadFonts() async {
  // Next to the Dart SDK that runs this, in the Flutter one.
  String folder = File(Platform.resolvedExecutable).parent.path;
  while (!Directory('$folder/bin/cache/artifacts/material_fonts')
      .existsSync()) {
    final String parent = Directory(folder).parent.path;
    if (parent == folder) throw StateError('Flutter fonts not found');
    folder = parent;
  }
  folder = '$folder/bin/cache/artifacts/material_fonts';
  Future<ByteData> read(String path) async =>
      ByteData.sublistView(await File(path).readAsBytes());
  await (FontLoader('Roboto')
        ..addFont(read('$folder/Roboto-Regular.ttf'))
        ..addFont(read('$folder/Roboto-Medium.ttf'))
        ..addFont(read('$folder/Roboto-Bold.ttf')))
      .load();
  await (FontLoader(
    'MaterialIcons',
  )..addFont(read('$folder/MaterialIcons-Regular.otf'))).load();
  await (FontLoader(
    'RobotoMono',
  )..addFont(read('assets/fonts/RobotoMono-Regular.ttf'))).load();
}

void main() {
  late Directory root;

  setUpAll(loadFonts);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_screenshots');
    DatabaseService.documentsPath = () async => root.path;
    DatabaseTurn.reset();
  });

  tearDown(() async {
    await ReaxDB.closeAll();
    if (await root.exists()) await root.delete(recursive: true);
  });

  void shot(
    String name,
    Size size,
    Brightness brightness,
    Future<void> Function(WidgetTester tester) prepare,
  ) {
    testWidgets(name, (WidgetTester tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.platformBrightnessTestValue = brightness;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final GlobalKey screen = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(key: screen, child: const ReaxDBExampleApp()),
      );
      await settle(tester);
      await prepare(tester);
      // Long enough for the ripple of the last tap to go.
      await settle(tester, 100);
      await tester.runAsync(() async {
        final RenderRepaintBoundary boundary =
            screen.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final ui.Image image = await boundary.toImage(pixelRatio: 2);
        final ByteData? png = await image.toByteData(
          format: ui.ImageByteFormat.png,
        );
        final File file = File('build/screenshots/$name.png');
        await file.create(recursive: true);
        await file.writeAsBytes(png!.buffer.asUint8List());
      });
      await tester.pumpWidget(const SizedBox.shrink());
      await settle(tester);
    });
  }

  Future<void> tap(WidgetTester tester, String text) async {
    // Buttons are disabled while their database is busy.
    final Finder button = find.ancestor(
      of: find.text(text),
      matching: find.byWidgetPredicate((Widget w) => w is ButtonStyleButton),
    );
    for (int i = 0; i < 100; i++) {
      if (find.text(text).evaluate().isNotEmpty &&
          (button.evaluate().isEmpty ||
              tester.widget<ButtonStyleButton>(button.last).enabled)) {
        break;
      }
      await settle(tester, 10);
    }
    await tester.tap(find.text(text).last);
    await settle(tester, 30);
  }

  Future<void> open(WidgetTester tester, String title) async {
    await tester.dragUntilVisible(
      find.text(title),
      find.byType(ListView),
      const Offset(0, -150),
    );
    await settle(tester, 20);
    await tap(tester, title);
    await settle(tester, 40);
  }

  Future<void> contacts(WidgetTester tester) async {
    await open(tester, 'Live queries');
    for (int i = 0; i < 6; i++) {
      await tap(tester, 'Add contact');
    }
    await tester.tap(find.byTooltip('Add to favorites').at(1));
    await settle(tester, 30);
  }

  shot('home', phone, Brightness.light, (WidgetTester tester) async {
    await tap(tester, 'Save a record');
    await tap(tester, 'Save a record');
  });

  shot('live_queries', phone, Brightness.light, (WidgetTester tester) async {
    await contacts(tester);
    await tap(tester, 'In Madrid or favorites');
  });

  shot('transactions', phone, Brightness.dark, (WidgetTester tester) async {
    await open(tester, 'Transactions');
    await tap(tester, 'Transfer 50');
    await tap(tester, 'Transfer 10000');
  });

  shot('desktop', desktop, Brightness.light, contacts);

  shot('desktop_home', desktop, Brightness.dark, (WidgetTester tester) async {
    await tap(tester, 'Save a record');
  });

  for (final String title in <String>[
    'Key/value basics',
    'Typed collections',
    'Look inside',
    'Todo list',
    'Chat',
    'Speed',
    'Background engine',
    'Expiring entries',
  ]) {
    shot(
      'check_${title.toLowerCase().replaceAll(RegExp('[ /]'), '_')}',
      phone,
      title.length.isEven ? Brightness.light : Brightness.dark,
      (WidgetTester tester) async {
        await open(tester, title);
        switch (title) {
          case 'Key/value basics':
            await settle(tester, 100);
            await tester.tap(find.byTooltip('Insert sample entries'));
          case 'Typed collections':
            for (int i = 0; i < 4; i++) {
              await tap(tester, 'Hire someone');
            }
          case 'Look inside':
            await tap(tester, 'Show the code');
          case 'Speed':
            await tap(tester, 'Measure');
            await settle(tester, 400);
        }
      },
    );
  }
}
