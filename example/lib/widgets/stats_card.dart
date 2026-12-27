import 'package:material_ui/material_ui.dart';

/// A single labelled measurement shown in a [StatsCard].
@immutable
class Stat {
  /// Creates a statistic.
  const Stat(this.label, this.value);

  /// Short name of the measurement.
  final String label;

  /// Formatted value.
  final String value;
}

/// A card showing a group of statistics read from the database.
class StatsCard extends StatelessWidget {
  /// Creates a statistics card.
  const StatsCard({super.key, required this.title, required this.stats});

  /// Heading of the group.
  final String title;

  /// The measurements to show.
  final List<Stat> stats;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 16),
            LayoutBuilder(
              builder: (BuildContext context, BoxConstraints size) {
                final int columns = (size.maxWidth / 130).floor().clamp(2, 6);
                return Wrap(
                  runSpacing: 16,
                  children: <Widget>[
                    for (final Stat stat in stats)
                      SizedBox(
                        width: (size.maxWidth / columns).floorToDouble(),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              stat.value,
                              style: theme.textTheme.titleLarge?.copyWith(
                                fontFeatures: const <FontFeature>[
                                  FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                            Text(stat.label, style: theme.textTheme.bodySmall),
                          ],
                        ),
                      ),
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}
