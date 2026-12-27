import 'dart:math';

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';

import '../services/database_turn.dart';
import 'code_block.dart';

/// Tells the demo below it how to go back, where it is not a page of its own
/// that the navigator can close.
class DemoBack extends InheritedWidget {
  /// Goes back with [onBack], if it is not null.
  const DemoBack({super.key, required this.onBack, required super.child});

  /// Closes the demo.
  final VoidCallback? onBack;

  @override
  bool updateShouldNotify(DemoBack oldWidget) => onBack != oldWidget.onBack;
}

/// The bar at the top of a demo.
class DemoAppBar extends StatelessWidget implements PreferredSizeWidget {
  /// Creates the bar.
  const DemoAppBar({
    super.key,
    required this.title,
    this.actions = const <Widget>[],
  });

  /// Name of the demo.
  final String title;

  /// Buttons on the right.
  final List<Widget> actions;

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);

  @override
  Widget build(BuildContext context) {
    final VoidCallback? back = context
        .dependOnInheritedWidgetOfExactType<DemoBack>()
        ?.onBack;
    return AppBar(
      leading: back == null ? null : BackButton(onPressed: back),
      title: Text(title),
      actions: actions,
    );
  }
}

/// The page layout shared by every demo: a title, a short explanation, the
/// snippet the demo is built from, and the demo itself.
class DemoScaffold extends StatelessWidget {
  /// Creates a demo page.
  const DemoScaffold({
    super.key,
    required this.title,
    required this.description,
    required this.snippet,
    required this.child,
    this.actions = const <Widget>[],
    this.scrollable = true,
  });

  /// Page title, shown in the app bar.
  final String title;

  /// One or two sentences describing what the demo shows.
  final String description;

  /// The ReaxDB calls the demo is built from.
  final String snippet;

  /// The demo body.
  final Widget child;

  /// Extra app bar actions.
  final List<Widget> actions;

  /// Whether the body is as tall as its content. Demos with a list that takes
  /// the rest of the screen pass false, and put that list in a [ListRoom].
  final bool scrollable;

  /// The width from which the code fits next to the demo.
  static const double _wide = 1000;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: DemoAppBar(title: title, actions: actions),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints size) {
            final bool wide = size.maxWidth >= _wide;
            final double width = size.maxWidth * (wide ? 6 / 11 : 1) - 32;
            // Padding and not a maximum width, which is left out when the
            // height of the page is worked out.
            final Widget text = Padding(
              padding: EdgeInsets.only(right: max(0, width - 640)),
              child: Text(
                description,
                style: Theme.of(context).textTheme.bodyLarge,
              ),
            );
            // The demo stays in the same place of the tree at any width:
            // resizing the window must not start it over.
            return Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Expanded(
                  flex: 6,
                  child: _demo(size.maxHeight, <Widget>[
                    text,
                    if (!wide) SnippetTile(code: snippet),
                  ]),
                ),
                if (wide)
                  Expanded(
                    flex: 5,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(8, 8, 24, 24),
                      child: CodeBlock(code: snippet),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }

  /// The demo itself, under [header].
  Widget _demo(double height, List<Widget> header) {
    final Widget top = Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: header,
      ),
    );
    if (!scrollable) {
      // As tall as the screen, or taller and scrolling when that is too
      // little: a small phone, large text, or the keyboard open.
      return SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: max(0, height)),
          child: IntrinsicHeight(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                top,
                const SizedBox(height: 12),
                Expanded(child: child),
              ],
            ),
          ),
        ),
      );
    }
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          top,
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
            child: child,
          ),
        ],
      ),
    );
  }
}

/// The place of a list in a demo that is not [DemoScaffold.scrollable]: what
/// the rest of the page leaves free, and never less than [least].
class ListRoom extends SingleChildRenderObjectWidget {
  /// Creates the room for the list [child].
  const ListRoom({super.key, required Widget super.child});

  /// The least height that is of use.
  static const double least = 160;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderListRoom();
}

/// A list cannot say how tall it wants to be, so this answers for it.
class _RenderListRoom extends RenderProxyBox {
  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) => 0;

  @override
  double computeMinIntrinsicHeight(double width) => ListRoom.least;

  @override
  double computeMaxIntrinsicHeight(double width) => ListRoom.least;
}

/// A [DemoScaffold] that opens a database before showing its body and closes
/// it when the page is popped.
///
/// Flutter disposes children before their parent, so [builder]'s subtree has
/// already cancelled its subscriptions by the time the database is closed.
class DatabaseDemoScaffold extends StatefulWidget {
  /// Creates a demo page backed by a database.
  const DatabaseDemoScaffold({
    super.key,
    required this.title,
    required this.description,
    required this.snippet,
    required this.open,
    required this.builder,
    this.scrollable = true,
  });

  /// Page title, shown in the app bar.
  final String title;

  /// One or two sentences describing what the demo shows.
  final String description;

  /// The ReaxDB calls the demo is built from.
  final String snippet;

  /// Opens the database this page uses.
  final Future<ReaxDB> Function() open;

  /// Builds the body once the database is open.
  final Widget Function(BuildContext context, ReaxDB db) builder;

  /// Whether the page scrolls as a whole.
  final bool scrollable;

  @override
  State<DatabaseDemoScaffold> createState() => _DatabaseDemoScaffoldState();
}

class _DatabaseDemoScaffoldState extends State<DatabaseDemoScaffold> {
  ReaxDB? _db;
  DatabaseTurn? _turn;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _openDatabase();
  }

  Future<void> _openDatabase() async {
    final DatabaseTurn turn = await DatabaseTurn.take(widget.title);
    if (!mounted) return turn.end();
    try {
      final ReaxDB db = await widget.open();
      if (!mounted) return turn.end(db.close());
      _turn = turn;
      setState(() => _db = db);
    } catch (error) {
      turn.end();
      // Typed exceptions are rendered by name; anything else is shown as is.
      if (mounted) setState(() => _error = error);
    }
  }

  @override
  void dispose() {
    // Closing drains work already accepted, so it is not awaited here.
    _turn?.end(_db?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ReaxDB? db = _db;
    final Object? error = _error;
    if (error != null) {
      return DemoScaffold(
        title: widget.title,
        description: widget.description,
        snippet: widget.snippet,
        child: ErrorCard(error: error),
      );
    }
    if (db == null) {
      return Scaffold(
        appBar: DemoAppBar(title: widget.title),
        body: const Center(child: CircularProgressIndicator()),
      );
    }
    return DemoScaffold(
      title: widget.title,
      description: widget.description,
      snippet: widget.snippet,
      scrollable: widget.scrollable,
      child: widget.builder(context, db),
    );
  }
}

/// A demo's code, one tap away.
class SnippetTile extends StatefulWidget {
  /// Creates a snippet tile.
  const SnippetTile({super.key, required this.code});

  /// The source to display.
  final String code;

  @override
  State<SnippetTile> createState() => _SnippetTileState();
}

class _SnippetTileState extends State<SnippetTile> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const SizedBox(height: 4),
        TextButton.icon(
          style: TextButton.styleFrom(padding: EdgeInsets.zero),
          onPressed: () => setState(() => _open = !_open),
          icon: Icon(_open ? Icons.expand_less : Icons.code, size: 20),
          label: Text(_open ? 'Hide the code' : 'Show the code'),
        ),
        AnimatedSize(
          duration: MediaQuery.disableAnimationsOf(context)
              ? Duration.zero
              : const Duration(milliseconds: 200),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: _open
              ? ConstrainedBox(
                  // Leaves room for the demo under it.
                  constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * 0.45,
                  ),
                  child: SingleChildScrollView(
                    child: CodeBlock(code: widget.code),
                  ),
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

/// Shows a database error, including the typed exception name.
class ErrorCard extends StatelessWidget {
  /// Creates an error card for [error].
  const ErrorCard({super.key, required this.error});

  /// The error to describe.
  final Object error;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Card(
      color: theme.colorScheme.errorContainer,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Icon(
                  Icons.error_outline,
                  color: theme.colorScheme.onErrorContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    error is ReaxDbException
                        ? error.runtimeType.toString()
                        : 'Error',
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: theme.colorScheme.onErrorContainer,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              error is ReaxDbException
                  ? (error as ReaxDbException).message
                  : error.toString(),
              style: theme.textTheme.bodyMedium?.copyWith(
                color: theme.colorScheme.onErrorContainer,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
