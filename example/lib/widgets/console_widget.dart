import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// Severity of a console line. It only affects colouring.
enum LogTone {
  /// Neutral progress output.
  info,

  /// An operation completed as expected.
  success,

  /// Something worth noticing, but not a failure.
  warning,

  /// An operation failed.
  failure,
}

/// One line of console output.
@immutable
class ConsoleLine {
  /// Creates a console line.
  const ConsoleLine(this.text, this.tone);

  /// The text to display.
  final String text;

  /// How the line is coloured.
  final LogTone tone;
}

/// Collects the console output of one demo screen.
///
/// Screens create a controller in `initState` and dispose it in `dispose`,
/// exactly like a [TextEditingController].
class ConsoleController extends ValueNotifier<List<ConsoleLine>> {
  /// Creates an empty console.
  ConsoleController() : super(const <ConsoleLine>[]);

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _add(String text, LogTone tone) {
    // An action goes on for a moment after its page is left.
    if (_disposed) return;
    value = <ConsoleLine>[...value, ConsoleLine(text, tone)];
  }

  /// Appends neutral output.
  void info(String text) => _add(text, LogTone.info);

  /// Appends output describing a successful operation.
  void success(String text) => _add(text, LogTone.success);

  /// Appends output describing something noteworthy.
  void warning(String text) => _add(text, LogTone.warning);

  /// Appends output describing a failure.
  void failure(String text) => _add(text, LogTone.failure);

  /// Appends a section title, preceded by a blank line.
  void section(String title) {
    if (value.isNotEmpty) _add('', LogTone.info);
    _add(title, LogTone.info);
  }

  /// Removes every line.
  void clear() => value = const <ConsoleLine>[];
}

/// A terminal-style view of the output collected by a [ConsoleController].
///
/// New lines scroll into view, so the newest output is always the visible
/// output.
class ConsoleWidget extends StatefulWidget {
  /// Creates a console view.
  const ConsoleWidget({super.key, required this.controller, this.height = 280});

  /// The controller holding the lines to display.
  final ConsoleController controller;

  /// Fixed height of the console body.
  final double height;

  @override
  State<ConsoleWidget> createState() => _ConsoleWidgetState();
}

class _ConsoleWidgetState extends State<ConsoleWidget> {
  final ScrollController _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients) return;
      _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  static Color _color(ExampleColors colors, LogTone tone) => switch (tone) {
    LogTone.info => colors.onCode,
    LogTone.success => colors.codeString,
    LogTone.warning => colors.codeKeyword,
    LogTone.failure => colors.codeError,
  };

  @override
  Widget build(BuildContext context) {
    final ExampleColors colors = ExampleColors.of(context);
    return ValueListenableBuilder<List<ConsoleLine>>(
      valueListenable: widget.controller,
      builder: (BuildContext context, List<ConsoleLine> lines, _) {
        if (lines.isNotEmpty) _scrollToEnd();
        return Container(
          height: widget.height,
          width: double.infinity,
          decoration: BoxDecoration(
            color: colors.code,
            borderRadius: BorderRadius.circular(12),
          ),
          child: lines.isEmpty
              ? Center(
                  child: Text(
                    'Run an action to see output here.',
                    style: TextStyle(color: colors.codeComment),
                  ),
                )
              : Stack(
                  children: <Widget>[
                    ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.fromLTRB(16, 16, 56, 16),
                      itemCount: lines.length,
                      itemBuilder: (BuildContext context, int index) => Text(
                        lines[index].text,
                        style: TextStyle(
                          fontFamily: monoFont,
                          fontSize: 12.5,
                          height: 1.55,
                          color: _color(colors, lines[index].tone),
                        ),
                      ),
                    ),
                    Positioned(
                      top: 4,
                      right: 4,
                      child: IconButton(
                        onPressed: widget.controller.clear,
                        icon: Icon(
                          Icons.clear_all,
                          size: 20,
                          color: colors.codeComment,
                        ),
                        tooltip: 'Clear output',
                      ),
                    ),
                  ],
                ),
        );
      },
    );
  }
}
