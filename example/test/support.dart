/// What the tests that mount whole screens share.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';
import 'package:reaxdb_example/services/database_service.dart';
import 'package:reaxdb_example/services/database_turn.dart';

/// Loads the fonts of the app. The one tests have by default is a row of
/// squares, much wider than any real text.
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

/// Gives every test an empty directory for its databases.
void useTemporaryDatabases() {
  late Directory root;

  setUpAll(loadFonts);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('reaxdb_example_screens');
    DatabaseService.documentsPath = () async => root.path;
    DatabaseTurn.reset();
  });

  tearDown(() async {
    // After a failure a page may still be closing its database, which waits
    // for frames that do not come any more.
    await ReaxDB.closeAll().timeout(
      const Duration(seconds: 10),
      onTimeout: () {},
    );
    if (await root.exists()) await root.delete(recursive: true);
  });
}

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

/// [settle] until [done] is true, however slow the disk is.
Future<void> settleUntil(WidgetTester tester, bool Function() done) async {
  final Stopwatch watch = Stopwatch()..start();
  while (!done() && watch.elapsed < const Duration(minutes: 1)) {
    await settle(tester, rounds: 10);
  }
  expect(done(), isTrue);
}

/// Whether [finder] finds anything.
bool shows(Finder finder) => finder.evaluate().isNotEmpty;

/// Taps the button [label], once it is there and not disabled by whatever is
/// still going on.
Future<void> press(WidgetTester tester, String label) async {
  final Finder text = find.text(label);
  await settleUntil(tester, () {
    if (!shows(text)) return false;
    final Finder button = find.ancestor(
      of: text.first,
      matching: find.bySubtype<ButtonStyleButton>(),
    );
    return !shows(button) ||
        tester.widget<ButtonStyleButton>(button.first).enabled;
  });
  await tester.ensureVisible(text.first);
  await tester.pump();
  await tester.tap(text.first);
  await tester.pump();
}

/// Leaves the page and waits until it has closed its database. Closing it
/// needs frames, which stop at the end of the test.
Future<void> unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  bool closed = false;
  unawaited(DatabaseTurn.idle().then((_) => closed = true));
  await settleUntil(tester, () => closed);
  expect(tester.takeException(), isNull);
}

/// Makes the screen [size] large, in logical pixels.
void screen(WidgetTester tester, Size size, {double textScale = 1}) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.platformDispatcher.textScaleFactorTestValue = textScale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

/// Makes the screen that of a phone.
void phone(WidgetTester tester) => screen(tester, const Size(390, 844));
