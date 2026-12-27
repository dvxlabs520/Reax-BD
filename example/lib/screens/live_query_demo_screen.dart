import 'dart:async';
import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:reaxdb_dart/reaxdb_dart.dart';

import '../services/database_service.dart';
import '../widgets/demo_scaffold.dart';

/// A list that a query keeps up to date, with "or" and a unique index.
class LiveQueryDemoScreen extends StatelessWidget {
  /// Creates the live query demo.
  const LiveQueryDemoScreen({super.key});

  static const String _snippet = '''
// Never two contacts with the same email.
if (!db.hasIndex('contacts', 'email')) {
  await db.createIndex(
    'contacts',
    ['email'],
    unique: true,
  );
}

// In Madrid, or a favorite.
final contacts = db
    .query('contacts')
    .whereAny([
      (q) => q.whereEquals('city', 'Madrid'),
      (q) => q.whereEquals('favorite', true),
    ])
    .orderBy('name')
    .watch();

StreamBuilder(stream: contacts, builder: ...);
''';

  @override
  Widget build(BuildContext context) {
    return DatabaseDemoScaffold(
      title: 'Live queries',
      description:
          'The list below is a query. Add, favorite or remove a contact and '
          'it changes by itself: nothing here reloads it.',
      snippet: _snippet,
      open: () async {
        final ReaxDB db = await DatabaseService.open(
          'live_query',
          keepInMemory: true,
        );
        try {
          if (!db.hasIndex('contacts', 'email')) {
            await db.createIndex('contacts', <String>['email'], unique: true);
          }
          return db;
        } catch (_) {
          await db.close();
          rethrow;
        }
      },
      scrollable: false,
      builder: (BuildContext context, ReaxDB db) => _ContactsBody(db: db),
    );
  }
}

/// Which contacts the list shows.
enum _Filter {
  everyone('Everyone'),
  madrid('In Madrid'),
  madridOrFavorite('In Madrid or favorites');

  const _Filter(this.label);

  final String label;
}

class _ContactsBody extends StatefulWidget {
  const _ContactsBody({required this.db});

  final ReaxDB db;

  @override
  State<_ContactsBody> createState() => _ContactsBodyState();
}

class _ContactsBodyState extends State<_ContactsBody> {
  static const List<(String, String)> _people = <(String, String)>[
    ('Ana', 'Madrid'),
    ('Bruno', 'Lisbon'),
    ('Carla', 'Madrid'),
    ('Diego', 'Bogota'),
    ('Elena', 'Paris'),
    ('Farid', 'Madrid'),
    ('Grace', 'London'),
  ];

  _Filter _filter = _Filter.everyone;

  // Made once for every filter, and not in build: a new stream in every
  // build would run the query again each time.
  late Stream<List<Map<String, dynamic>>> _contacts = _watch(_filter);

  Stream<List<Map<String, dynamic>>> _watch(_Filter filter) {
    final QueryBuilder query = widget.db.query('contacts').orderBy('name');
    switch (filter) {
      case _Filter.everyone:
        break;
      case _Filter.madrid:
        query.whereEquals('city', 'Madrid');
      case _Filter.madridOrFavorite:
        query.whereAny(<void Function(QueryBuilder)>[
          (QueryBuilder q) => q.whereEquals('city', 'Madrid'),
          (QueryBuilder q) => q.whereEquals('favorite', true),
        ]);
    }
    return query.watch();
  }

  void _say(String text) => ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));

  /// Whether something is being saved: a second tap waits for the first.
  bool _saving = false;

  Future<void> _run(Future<void> Function() action) async {
    if (_saving) return;
    setState(() => _saving = true);
    await untilClosed(action);
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _add() async {
    // One more than the highest number in use, so that it is a free one
    // whichever contacts were deleted.
    int number = 0;
    for (final Map<String, dynamic> contact
        in await widget.db.query('contacts').find()) {
      final String? used = RegExp(r'\d+')
          .firstMatch(contact['email'] as String)
          ?.group(0);
      if (used != null) number = max(number, int.parse(used) + 1);
    }
    final (String name, String city) = _people[number % _people.length];
    await _save(name, city, '${name.toLowerCase()}$number@example.com');
  }

  /// Saves a contact with the email of one that is already there.
  Future<void> _addDuplicate() async {
    final Map<String, dynamic>? first = await widget.db
        .query('contacts')
        .orderBy('name')
        .findOne();
    if (first == null) {
      if (mounted) _say('Add a contact first.');
      return;
    }
    await _save('Copy of ${first['name']}', 'Rome', first['email'] as String);
  }

  Future<void> _save(String name, String city, String email) async {
    final String id = '${DateTime.now().microsecondsSinceEpoch}';
    try {
      await widget.db.put('contacts:$id', <String, dynamic>{
        'id': id,
        'name': name,
        'city': city,
        'email': email,
        'favorite': false,
      });
    } on UniqueConstraintException {
      if (mounted) _say('Refused: $email is taken. Nothing was saved.');
    }
  }

  Future<void> _toggle(Map<String, dynamic> contact) => untilClosed(
    () => widget.db.put('contacts:${contact['id']}', <String, dynamic>{
      ...contact,
      'favorite': !(contact['favorite'] as bool),
    }),
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              for (final _Filter filter in _Filter.values)
                ChoiceChip(
                  label: Text(filter.label),
                  selected: filter == _filter,
                  onSelected: (_) => setState(() {
                    _filter = filter;
                    _contacts = _watch(filter);
                  }),
                ),
            ],
          ),
        ),
        Expanded(
          child: ListRoom(
            child: StreamBuilder<List<Map<String, dynamic>>>(
              stream: _contacts,
              builder:
                  (
                    BuildContext context,
                    AsyncSnapshot<List<Map<String, dynamic>>> snapshot,
                  ) {
                    if (snapshot.hasError) {
                      return SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: ErrorCard(error: snapshot.error!),
                      );
                    }
                    final List<Map<String, dynamic>>? contacts = snapshot.data;
                    if (contacts == null) return const SizedBox.shrink();
                    if (contacts.isEmpty) {
                      return const Center(child: Text('No contacts here yet.'));
                    }
                    return ListView.builder(
                      itemCount: contacts.length,
                      itemBuilder: (BuildContext context, int index) =>
                          _tile(contacts[index]),
                    );
                  },
            ),
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.icon(
                  onPressed: _saving ? null : () => _run(_add),
                  icon: const Icon(Icons.person_add_alt),
                  label: const Text('Add contact'),
                ),
                OutlinedButton.icon(
                  onPressed: _saving ? null : () => _run(_addDuplicate),
                  icon: const Icon(Icons.copy_outlined),
                  label: const Text('Add with a taken email'),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _tile(Map<String, dynamic> contact) {
    final bool favorite = contact['favorite'] as bool;
    return ListTile(
      key: ValueKey<String>(contact['id'] as String),
      title: Text(contact['name'] as String),
      subtitle: Text('${contact['city']}, ${contact['email']}'),
      leading: IconButton(
        tooltip: favorite ? 'Remove from favorites' : 'Add to favorites',
        icon: Icon(favorite ? Icons.star : Icons.star_border),
        color: favorite ? Theme.of(context).colorScheme.primary : null,
        onPressed: () => _toggle(contact),
      ),
      trailing: IconButton(
        tooltip: 'Delete',
        icon: const Icon(Icons.delete_outline),
        onPressed: () =>
            untilClosed(() => widget.db.delete('contacts:${contact['id']}')),
      ),
    );
  }
}
