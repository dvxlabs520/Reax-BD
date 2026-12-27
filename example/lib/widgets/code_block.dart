import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../theme.dart';

/// Dart code with colors and a button that copies it.
class CodeBlock extends StatelessWidget {
  /// Creates a code block.
  const CodeBlock({super.key, required this.code});

  /// The source to display.
  final String code;

  static final RegExp _tokens = RegExp(
    r"(//[^\n]*)" // comments
    r"|('(?:[^'\\\n]|\\.)*')" // strings
    r'|\b(final|const|await|async|for|in|if|else|return|new|true|false|null|'
    r'class|void|try|catch|on|\d+)\b',
  );

  List<TextSpan> _spans(ExampleColors colors) {
    final String source = code.trim();
    final List<TextSpan> spans = <TextSpan>[];
    int at = 0;
    for (final RegExpMatch match in _tokens.allMatches(source)) {
      if (match.start > at) {
        spans.add(TextSpan(text: source.substring(at, match.start)));
      }
      final Color color = match[1] != null
          ? colors.codeComment
          : match[2] != null
          ? colors.codeString
          : colors.codeKeyword;
      spans.add(
        TextSpan(
          text: match[0],
          style: TextStyle(color: color),
        ),
      );
      at = match.end;
    }
    spans.add(TextSpan(text: source.substring(at)));
    return spans;
  }

  @override
  Widget build(BuildContext context) {
    final ExampleColors colors = ExampleColors.of(context);
    return Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: colors.code,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.fromLTRB(16, 16, 8, 16),
              child: Text.rich(
                TextSpan(children: _spans(colors)),
                style: TextStyle(
                  fontFamily: monoFont,
                  fontSize: 12.5,
                  height: 1.55,
                  color: colors.onCode,
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(4),
            child: IconButton(
              tooltip: 'Copy the code',
              icon: Icon(Icons.copy, size: 18, color: colors.codeComment),
              onPressed: () => _copy(context),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _copy(BuildContext context) async {
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    await Clipboard.setData(ClipboardData(text: code.trim()));
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('Code copied')));
  }
}
