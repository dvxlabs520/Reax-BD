/// Compares this code with a published version: same answers, and not slower.
///
///     dart run tool/quality/compare.dart [--version 2.7.0] [--seeds 10]
///         [--first-seed 1] [--jobs 4] [--answers] [--times]
///
/// Without `--version` it takes the newest one on pub.dev. `--answers` and
/// `--times` run only that half.
///
/// Exits with 1 when an answer differs or something takes longer than it
/// did. A difference that is wanted goes in [acceptedAnswers] or
/// [acceptedTimes] with its reason, and leaves again with the next release.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;

/// Lines that may differ, by a pattern that both have to match.
const Map<String, String> acceptedAnswers = <String, String>{};

/// Work that may take longer than before.
const Map<String, String> acceptedTimes = <String, String>{
  'findOne, whereIn 200 values':
      'since 2.7.1 all the values show one moment, up to 0.25 ms per query',
};

/// Slower than this many times the published version is a failure...
const double _slower = 1.5;

/// ...when it is also this much slower, which leaves noise out.
const int _slowerMicros = 4000;

const List<String> _modes = <String>[
  'disk',
  'memory',
  'background',
  'encrypted',
];
const List<String> _groups = <String>[
  'values',
  'queries',
  'writes',
  'background',
  'memory',
  'encrypted',
];

Future<void> main(List<String> arguments) async {
  String? option(String name) {
    final int at = arguments.indexOf('--$name');
    return at < 0 ? null : arguments[at + 1];
  }

  final bool onlyAnswers = arguments.contains('--answers');
  final bool onlyTimes = arguments.contains('--times');
  final String version = option('version') ?? await _published();
  final int seeds = int.parse(option('seeds') ?? '10');
  final int firstSeed = int.parse(option('first-seed') ?? '1');
  final int jobs = int.parse(option('jobs') ?? '4');

  final Directory work = Directory.systemTemp.createTempSync('reaxdb_cmp_');
  bool passed = true;
  try {
    stdout.writeln('Comparing with $version');
    final List<_Build> builds = await Future.wait(<Future<_Build>>[
      _Build.create(work, 'before', version),
      _Build.create(
        work,
        'now',
        '{path: ${jsonEncode(Directory.current.path)}}',
      ),
    ]);
    if (!onlyTimes) {
      passed = await _compareAnswers(work, builds, firstSeed, seeds, jobs);
    }
    if (!onlyAnswers) passed = await _compareTimes(work, builds) && passed;
  } finally {
    work.deleteSync(recursive: true);
  }
  stdout.writeln(passed ? 'Passed' : 'FAILED');
  exitCode = passed ? 0 : 1;
}

/// The newest published version.
Future<String> _published() async {
  final HttpClient client = HttpClient();
  try {
    final HttpClientRequest request = await client.getUrl(
      Uri.parse('https://pub.dev/api/packages/reaxdb_dart'),
    );
    final HttpClientResponse response = await request.close();
    final Object? body = jsonDecode(
      await response.transform(utf8.decoder).join(),
    );
    return ((body! as Map<String, dynamic>)['latest']
            as Map<String, dynamic>)['version']
        as String;
  } finally {
    client.close();
  }
}

/// The two programs, compiled against one version of the package.
class _Build {
  _Build(this.directory);

  final String directory;

  static Future<_Build> create(
    Directory work,
    String name,
    String dependency,
  ) async {
    final String directory = p.join(work.path, name);
    Directory(directory).createSync();
    File(p.join(directory, 'pubspec.yaml')).writeAsStringSync(
      'name: compare\n'
      "environment: {sdk: '>=3.12.0 <4.0.0'}\n"
      'dependencies: {reaxdb_dart: $dependency}\n',
    );
    for (final String program in <String>['workload', 'timing']) {
      File(
        p.join('tool', 'quality', '$program.dart'),
      ).copySync(p.join(directory, '$program.dart'));
    }
    await _dart(directory, <String>['pub', 'get']);
    await Future.wait(<Future<void>>[
      for (final String program in <String>['workload', 'timing'])
        _dart(directory, <String>[
          'compile',
          'exe',
          '$program.dart',
          '-o',
          '$program.exe',
        ]),
    ]);
    return _Build(directory);
  }

  static Future<void> _dart(String directory, List<String> arguments) async {
    final ProcessResult result = await Process.run(
      Platform.resolvedExecutable,
      arguments,
      workingDirectory: directory,
    );
    if (result.exitCode != 0) {
      throw StateError(
        'dart ${arguments.join(' ')} in $directory:\n'
        '${result.stdout}${result.stderr}',
      );
    }
  }

  Future<String> run(String program, List<String> arguments) async {
    final Process process = await Process.start(
      p.join(directory, '$program.exe'),
      arguments,
    );
    final Future<String> output = process.stdout.transform(utf8.decoder).join();
    final Future<String> errors = process.stderr.transform(utf8.decoder).join();
    final int code = await process.exitCode.timeout(
      const Duration(minutes: 5),
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    if (code != 0) {
      throw StateError(
        '$program ${arguments.join(' ')} ended with $code: ${await errors}',
      );
    }
    return output;
  }
}

Future<bool> _compareAnswers(
  Directory work,
  List<_Build> builds,
  int firstSeed,
  int seeds,
  int jobs,
) async {
  final List<(String, int)> pending = <(String, int)>[
    for (int seed = firstSeed; seed < firstSeed + seeds; seed++)
      for (final String mode in _modes) (mode, seed),
  ];
  int lines = 0;
  int different = 0;
  Future<void> worker() async {
    while (pending.isNotEmpty) {
      final (String mode, int seed) = pending.removeLast();
      // Encrypting in Dart is slow, so those runs are shorter.
      final int operations = mode == 'encrypted' ? 300 : 1000;
      final List<List<String>> logs = <List<String>>[];
      for (final (int i, _Build build) in builds.indexed) {
        final Directory directory = Directory(
          p.join(work.path, '$mode-$seed-$i'),
        )..createSync();
        await build.run('workload', <String>[
          '$seed',
          mode,
          directory.path,
          '$operations',
        ]);
        logs.add(File(p.join(directory.path, 'log')).readAsLinesSync());
        directory.deleteSync(recursive: true);
      }
      lines += logs[1].length;
      final String? difference = _firstDifference(logs[0], logs[1]);
      if (difference != null) {
        different++;
        stdout.writeln('Different: $mode, seed $seed\n$difference');
      }
    }
  }

  await Future.wait(<Future<void>>[for (int i = 0; i < jobs; i++) worker()]);
  stdout.writeln(
    'Answers: $lines compared in ${seeds * _modes.length} runs, '
    '$different runs differ',
  );
  return different == 0;
}

String? _firstDifference(List<String> before, List<String> now) {
  String cut(String line) =>
      line.length > 400 ? '${line.substring(0, 400)}...' : line;
  bool accepted(String a, String b) => acceptedAnswers.keys.any(
    (String pattern) =>
        a.contains(RegExp(pattern)) && b.contains(RegExp(pattern)),
  );

  for (int i = 0; i < max(before.length, now.length); i++) {
    final String a = i < before.length ? before[i] : '(ended)';
    final String b = i < now.length ? now[i] : '(ended)';
    if (a == b || accepted(a, b)) continue;
    int at = 0;
    while (at < min(a.length, b.length) && a[at] == b[at]) {
      at++;
    }
    final int from = max(0, at - 60);
    return '  before: ${cut(a.substring(from))}\n'
        '  now:    ${cut(b.substring(from))}';
  }
  return null;
}

Future<bool> _compareTimes(Directory work, List<_Build> builds) async {
  final List<Map<String, int>> best = <Map<String, int>>[
    <String, int>{},
    <String, int>{},
  ];
  int runs = 0;

  Future<void> measure(String group) async {
    // One at a time, and taking turns, so both see the same machine.
    runs++;
    for (final int i in runs.isOdd ? <int>[0, 1] : <int>[1, 0]) {
      final Directory directory = Directory(p.join(work.path, 'time-$runs-$i'))
        ..createSync();
      final String output = await builds[i].run('timing', <String>[
        group,
        directory.path,
      ]);
      directory.deleteSync(recursive: true);
      for (final String line in const LineSplitter().convert(output)) {
        final [String name, String micros] = line.split('\t');
        final int time = int.parse(micros);
        best[i][name] = min(best[i][name] ?? time, time);
      }
    }
  }

  bool isSlower(String name) =>
      best[1][name]! > best[0][name]! * _slower &&
      best[1][name]! - best[0][name]! > _slowerMicros;

  final List<String> slower = <String>[];
  for (final String group in _groups) {
    final Set<String> known = best[1].keys.toSet();
    for (int i = 0; i < 2; i++) {
      await measure(group);
    }
    final List<String> names = <String>[
      for (final String name in best[1].keys)
        if (!known.contains(name)) name,
    ];
    // What looks slower gets more tries: noise only ever adds time.
    for (int i = 0; i < 4 && names.any(isSlower); i++) {
      await measure(group);
    }
    for (final String name in names) {
      final bool failed = isSlower(name);
      final String? reason = acceptedTimes[name];
      if (failed && reason == null) slower.add(name);
      stdout.writeln(
        '${name.padRight(32)}'
        '${(best[0][name]! / 1000).toStringAsFixed(1).padLeft(9)} ms ->'
        '${(best[1][name]! / 1000).toStringAsFixed(1).padLeft(9)} ms'
        '${!failed
            ? ''
            : reason == null
            ? '  SLOWER'
            : '  slower, accepted: $reason'}',
      );
    }
  }
  stdout.writeln('Times: ${best[1].length} compared, ${slower.length} slower');
  return slower.isEmpty;
}
