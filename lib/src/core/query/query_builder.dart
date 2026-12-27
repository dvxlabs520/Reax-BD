/// Fluent query building and execution.
library;

import 'dart:async';
import 'dart:typed_data';

import '../../domain/entities/database_entity.dart';
import '../errors/exceptions.dart';
import '../indexing/index_manager.dart';
import '../indexing/secondary_index.dart';
import '../streams/reactive_stream.dart' show HubObserver;
import '../util/code_point_order.dart';
import '../util/copy_on_write.dart';
import 'aggregation.dart';
import 'document_store.dart';

/// Operators available for database queries.
enum QueryOperator {
  /// Field equals the value (index total order: `5` matches `5.0`,
  /// lists and maps compare structurally, and `null` is queryable).
  equals,

  /// Field differs from the value.
  notEquals,

  /// Field is strictly greater than the value.
  greaterThan,

  /// Field is greater than or equal to the value.
  greaterThanOrEqual,

  /// Field is strictly less than the value.
  lessThan,

  /// Field is less than or equal to the value.
  lessThanOrEqual,

  /// Field is within `[start, end]`, both inclusive.
  between,

  /// Field equals one of the listed values.
  inList,

  /// String field contains the substring, or list field contains the value.
  contains,
}

/// A single condition of a query.
final class QueryCondition {
  /// Creates a condition comparing [field] against [value] using [operator].
  ///
  /// [field] may be a dotted path addressing nested maps (`address.city`).
  const QueryCondition({
    required this.field,
    required this.operator,
    required this.value,
  });

  /// Dotted path of the document field.
  final String field;

  /// Comparison operator.
  final QueryOperator operator;

  /// Value to compare against.
  final dynamic value;
}

/// One alternative of [QueryBuilder.whereAny]: a document matches when it
/// satisfies every one of [conditions] and at least one filter of every list
/// in [anyOf].
final class QueryFilter {
  /// Creates a filter.
  const QueryFilter(this.conditions, this.anyOf);

  /// Conditions that must all be satisfied.
  final List<QueryCondition> conditions;

  /// Lists of alternatives.
  final List<List<QueryFilter>> anyOf;
}

/// Fluent interface for building and executing collection queries.
///
/// Non-indexed queries scan the entire collection via the [DocumentStore]
/// (which is backed by `StorageEngine.scan`), so every document is visible no
/// matter what its id looks like. When an [IndexManager] is provided and an
/// index can serve part of the query, candidate ids come from the index and
/// every condition is still re-checked against the loaded documents.
///
/// All value comparisons - conditions, `orderBy`, aggregation - use the
/// single total order defined in `secondary_index.dart`, so indexed and
/// scanned execution can never disagree.
class QueryBuilder {
  /// Creates a query over [collection].
  QueryBuilder({
    required this.collection,
    required this._store,
    this._indexManager,
    this._runner,
    this._observe,
  });

  /// The collection this query targets.
  final String collection;

  final DocumentStore _store;
  final IndexManager? _indexManager;

  /// Runs the terminal operations somewhere else instead: in the engine
  /// isolate of a database opened with `background: true`.
  final QueryRunner? _runner;

  /// Hands change events to an observer, for [watch].
  final void Function() Function(HubObserver observer)? _observe;
  final List<QueryCondition> _conditions = [];
  final List<List<QueryFilter>> _anyOf = [];
  final List<_JoinSpec> _joins = [];
  int? _limitValue;
  int? _offsetValue;
  String? _orderByField;
  bool _orderDescending = false;
  bool _orderNullsLast = false;
  AggregationBuilder? _aggregationBuilder;
  String? _textSearchQuery;
  String? _textSearchField;

  /// Adds a condition comparing [field] to [value] with [operator].
  QueryBuilder where(String field, QueryOperator operator, dynamic value) {
    _conditions.add(
      QueryCondition(field: field, operator: operator, value: value),
    );
    return this;
  }

  /// Adds an equality condition. `value` may be null to match documents
  /// whose field is null or missing.
  QueryBuilder whereEquals(String field, dynamic value) =>
      where(field, QueryOperator.equals, value);

  /// Adds an inequality condition.
  QueryBuilder whereNotEquals(String field, dynamic value) =>
      where(field, QueryOperator.notEquals, value);

  /// Adds a strictly-greater-than condition.
  QueryBuilder whereGreaterThan(String field, dynamic value) =>
      where(field, QueryOperator.greaterThan, value);

  /// Adds a greater-than-or-equal condition.
  QueryBuilder whereGreaterThanOrEqual(String field, dynamic value) =>
      where(field, QueryOperator.greaterThanOrEqual, value);

  /// Adds a strictly-less-than condition.
  QueryBuilder whereLessThan(String field, dynamic value) =>
      where(field, QueryOperator.lessThan, value);

  /// Adds a less-than-or-equal condition.
  QueryBuilder whereLessThanOrEqual(String field, dynamic value) =>
      where(field, QueryOperator.lessThanOrEqual, value);

  /// Adds an inclusive range condition.
  QueryBuilder whereBetween(String field, dynamic start, dynamic end) =>
      where(field, QueryOperator.between, [start, end]);

  /// Adds a membership condition.
  QueryBuilder whereIn(String field, List<dynamic> values) =>
      where(field, QueryOperator.inList, values);

  /// Adds a containment condition (substring for strings, element for lists).
  QueryBuilder whereContains(String field, dynamic value) =>
      where(field, QueryOperator.contains, value);

  /// Adds alternatives: a document must match at least one of them, besides
  /// the other conditions of this query.
  ///
  /// ```dart
  /// // Active users from Lima, or older than 60 wherever they live.
  /// db.query('users').whereEquals('active', true).whereAny([
  ///   (q) => q.whereEquals('city', 'Lima'),
  ///   (q) => q.whereGreaterThan('age', 60),
  /// ]);
  /// ```
  ///
  /// The conditions of one alternative must all hold, and an alternative can
  /// have a [whereAny] of its own. Only conditions can be added in it: no
  /// `orderBy`, `limit`, `search` and so on. With an empty list nothing
  /// matches, as with [whereIn]; an alternative without conditions matches
  /// everything.
  ///
  /// Indexes are used when one serves the other conditions, or when every
  /// alternative has one that serves it.
  QueryBuilder whereAny(List<void Function(QueryBuilder query)> alternatives) {
    final List<QueryFilter> filters = <QueryFilter>[];
    for (final void Function(QueryBuilder query) build in alternatives) {
      final QueryBuilder query = QueryBuilder(
        collection: collection,
        store: _store,
      );
      build(query);
      if (!query._hasOnlyConditions) {
        throw const QueryException(
          'An alternative of whereAny can only have conditions',
        );
      }
      filters.add(QueryFilter(query._conditions, query._anyOf));
    }
    _anyOf.add(filters);
    return this;
  }

  bool get _hasOnlyConditions =>
      _joins.isEmpty &&
      _limitValue == null &&
      _offsetValue == null &&
      _orderByField == null &&
      _aggregationBuilder == null &&
      _textSearchQuery == null;

  /// Sorts results by [field].
  ///
  /// Nulls sort first by default (they are the smallest values in the total
  /// order); pass [nullsLast] to move them to the end.
  QueryBuilder orderBy(
    String field, {
    bool descending = false,
    bool nullsLast = false,
  }) {
    _orderByField = field;
    _orderDescending = descending;
    _orderNullsLast = nullsLast;
    return this;
  }

  /// Limits the number of results. Must not be negative.
  QueryBuilder limit(int count) {
    if (count < 0) {
      throw const QueryException('limit must not be negative');
    }
    _limitValue = count;
    return this;
  }

  /// Skips the first [count] results. Must not be negative.
  QueryBuilder offset(int count) {
    if (count < 0) {
      throw const QueryException('offset must not be negative');
    }
    _offsetValue = count;
    return this;
  }

  /// Adds a case-insensitive text search over all string fields, or over
  /// [field] only when given.
  QueryBuilder search(String query, {String? field}) {
    _textSearchQuery = query;
    _textSearchField = field;
    return this;
  }

  /// Joins matching documents of [collection] where its [foreignField]
  /// equals this query's [localField]. Matches are attached to each result
  /// under `_joined_<collection>`.
  QueryBuilder join(String collection, String localField, String foreignField) {
    _joins.add(_JoinSpec(collection, localField, foreignField));
    return this;
  }

  /// Configures an aggregation to run with [executeAggregation].
  QueryBuilder aggregate(void Function(AggregationBuilder) builder) {
    _aggregationBuilder = AggregationBuilder();
    builder(_aggregationBuilder!);
    return this;
  }

  /// Executes the query and returns all matching documents.
  Future<List<Map<String, dynamic>>> find() async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.find, null)
          as List<Map<String, dynamic>>;
    }
    final List<Map<String, dynamic>> results = _orderByField == null
        ? await _findInOrder()
        : <Map<String, dynamic>>[
            for (final DocumentRecord record in await _findRecords())
              _output(record.document),
          ];
    if (_joins.isNotEmpty) {
      await _applyJoins(results);
    }
    return results;
  }

  /// The results of a query without `orderBy`, before the joins: the matches
  /// as they come, without a list of all of them first.
  Future<List<Map<String, dynamic>>> _findInOrder() async {
    final int skip = _offsetValue ?? 0;
    final int? limit = _limitValue;
    final List<Map<String, dynamic>> results = <Map<String, dynamic>>[];
    int seen = 0;
    bool add(Map<String, dynamic> document) {
      if (limit == 0) return false;
      if (seen++ >= skip) results.add(_output(document));
      return limit == null || results.length < limit;
    }

    await _forEachMatching(
      (DocumentRecord record) => add(record.document),
      visitDocument: add,
      expected: _stopAfter(limit, skip),
    );
    return results;
  }

  /// How many matches decide the results of a query without `orderBy`, or
  /// null for all of them. Null as well when the sum overflows: such a limit
  /// limits nothing.
  static int? _stopAfter(int? limit, int offset) =>
      limit != null && limit <= _maxInt - offset ? offset + limit : null;

  /// Streams the results of [find]: once when listened to, and again after
  /// every change that can affect them.
  ///
  /// ```dart
  /// final Stream<List<Map<String, dynamic>>> adults = db
  ///     .query('users')
  ///     .whereGreaterThanOrEqual('age', 18)
  ///     .orderBy('name')
  ///     .watch();
  /// ```
  ///
  /// A write to a document that neither matches nor was in the results is
  /// ignored. Several writes in a row can end up in one update, which always
  /// shows the latest state: nothing is missed, but not every intermediate
  /// state is seen. A document that expires leaves the results when it does.
  /// With [join], any change to a joined collection runs the query again.
  ///
  /// Every listener runs the query by itself, as it was when [watch] was
  /// called. While a listener is paused nothing runs; when it resumes it gets
  /// the latest results. An error of the query is delivered and the stream
  /// goes on. The stream ends when the database is closed, which includes
  /// `rekey`.
  ///
  /// Each update reads the matching documents again, so an index helps here
  /// as much as it does with [find].
  Stream<List<Map<String, dynamic>>> watch() {
    final void Function() Function(HubObserver)? observe = _observe;
    if (observe == null) {
      throw const QueryException('This query cannot be watched');
    }
    final QuerySpec spec = _spec();
    return Stream<List<Map<String, dynamic>>>.multi((
      MultiStreamController<List<Map<String, dynamic>>> controller,
    ) {
      final QueryBuilder query = QueryBuilder(
        collection: collection,
        store: _store,
        indexManager: _indexManager,
        runner: _runner,
      ).._load(spec);
      _LiveQuery(query, controller).start(observe);
    });
  }

  /// [find], with what a live query needs to know about the results.
  Future<WatchedDocuments> _findWatched() async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.watch, null)
          as WatchedDocuments;
    }
    final _Expiry expiry = _Expiry();
    List<String> ids = const <String>[];
    final List<DocumentRecord> records = await _findRecords(
      onMatched: (List<DocumentRecord> matched) {
        ids = <String>[for (final DocumentRecord record in matched) record.id];
        for (final DocumentRecord record in matched) {
          expiry.add(record.expiresAt);
        }
      },
    );
    final List<Map<String, dynamic>> results = [
      for (final DocumentRecord record in records) _output(record.document),
    ];
    if (_joins.isNotEmpty) await _applyJoins(results, expiry: expiry);
    return WatchedDocuments._(results, ids, expiry.first);
  }

  /// Executes the query and returns the first matching document, or null.
  ///
  /// Does not mutate this builder: calling [find] afterwards still returns
  /// every match.
  Future<Map<String, dynamic>?> findOne() async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.findOne, null)
          as Map<String, dynamic>?;
    }
    final List<DocumentRecord> records = await _findRecords(limitOverride: 1);
    if (records.isEmpty) return null;
    final List<Map<String, dynamic>> results = [
      _output(records.first.document),
    ];
    if (_joins.isNotEmpty) {
      await _applyJoins(results);
    }
    return results.first;
  }

  /// Counts matching documents without materializing the result list.
  ///
  /// With no conditions this only iterates keys and never decodes documents.
  /// It therefore also counts values under `collection:` that are not
  /// documents (a number, a string), which [find] skips. With conditions
  /// every candidate document is loaded and checked, so the cost is that of
  /// the equivalent [find] minus the result list.
  Future<int> count() async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.count, null) as int;
    }
    if (_conditions.isEmpty && _anyOf.isEmpty && _textSearchQuery == null) {
      return _applyWindowToCount(await _store.countDocuments(collection));
    }
    int matched = 0;
    await _forEachMatching((DocumentRecord _) {
      matched++;
      return true;
    }, anyOrder: true);
    return _applyWindowToCount(matched);
  }

  /// Executes the configured aggregation over the matching documents.
  Future<dynamic> executeAggregation() async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.executeAggregation, null);
    }
    final AggregationBuilder? builder = _aggregationBuilder;
    if (builder == null) {
      throw const QueryException(
        'No aggregation defined. Use aggregate() first.',
      );
    }
    return builder.execute(await find());
  }

  /// Returns the distinct values of [field] among matching documents.
  ///
  /// Distinctness follows the index total order, so `1` and `1.0` are one
  /// value and equal lists/maps deduplicate structurally.
  Future<List<dynamic>> distinct(String field) async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.distinct, field)
          as List<dynamic>;
    }
    final List<dynamic> values = [];
    final Map<String, List<dynamic>> buckets = <String, List<dynamic>>{};
    for (final Map<String, dynamic> doc in await find()) {
      final dynamic value = extractFieldValue(doc, field);
      if (value == null) continue;
      final List<dynamic> seen = buckets.putIfAbsent(
        totalOrderBucket(value),
        () => <dynamic>[],
      );
      if (!seen.any((dynamic v) => valuesEqual(v, value))) {
        seen.add(value);
        values.add(value);
      }
    }
    return values;
  }

  /// Applies [updates] to every matching document and returns how many were
  /// written. Documents are addressed by the storage key they were loaded
  /// from, never by an id reconstructed from their fields. A document that
  /// expires keeps its expiry. The keys of [updates] are top-level fields: a
  /// dotted path is not followed, so pass the whole nested map to change it.
  ///
  /// All the writes are one atomic batch: after a crash either every
  /// matching document has the update or none has. Documents are matched
  /// before the batch is written, so a write made in between can be
  /// overwritten; use a transaction for read-modify-write logic.
  Future<int> update(Map<String, dynamic> updates) async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.update, updates) as int;
    }
    final List<DocumentRecord> records = await _findRecords();
    await _store.putDocuments(collection, <DocumentRecord>[
      for (final DocumentRecord record in records)
        DocumentRecord(record.id, <String, dynamic>{
          ..._output(record.document),
          ...updates,
        }, expiresAt: record.expiresAt),
    ]);
    return records.length;
  }

  /// Deletes every matching document, in one atomic batch, and returns how
  /// many were removed.
  Future<int> delete() async {
    final QueryRunner? runner = _runner;
    if (runner != null) {
      return await runner(_spec(), QueryTerminal.delete, null) as int;
    }
    final List<DocumentRecord> records = await _findRecords();
    await _store.deleteDocuments(collection, <String>[
      for (final DocumentRecord record in records) record.id,
    ]);
    return records.length;
  }

  // --- execution ---------------------------------------------------------

  /// This query's state as plain data, for a [QueryRunner].
  QuerySpec _spec() => QuerySpec._(
    collection: collection,
    filter: _fixed(QueryFilter(_conditions, _anyOf)),
    joins: List<_JoinSpec>.of(_joins),
    limit: _limitValue,
    offset: _offsetValue,
    orderByField: _orderByField,
    orderDescending: _orderDescending,
    orderNullsLast: _orderNullsLast,
    aggregation: _aggregationBuilder,
    textSearchQuery: _textSearchQuery,
    textSearchField: _textSearchField,
  );

  /// A copy of [filter] that the caller can no longer change, not even
  /// through a list or map it passed to a condition.
  static QueryFilter _fixed(QueryFilter filter) => QueryFilter(
    <QueryCondition>[
      for (final QueryCondition condition in filter.conditions)
        condition.value is List || condition.value is Map
            ? QueryCondition(
                field: condition.field,
                operator: condition.operator,
                value: _copyOf(condition.value),
              )
            : condition,
    ],
    <List<QueryFilter>>[
      for (final List<QueryFilter> alternatives in filter.anyOf)
        <QueryFilter>[
          for (final QueryFilter alternative in alternatives)
            _fixed(alternative),
        ],
    ],
  );

  static Object? _copyOf(Object? value) => switch (value) {
    Uint8List() => Uint8List.fromList(value),
    List<dynamic>() => <dynamic>[for (final Object? e in value) _copyOf(e)],
    Map<String, dynamic>() => <String, dynamic>{
      for (final MapEntry<String, dynamic> e in value.entries)
        e.key: _copyOf(e.value),
    },
    Map<dynamic, dynamic>() => <dynamic, dynamic>{
      for (final MapEntry<dynamic, dynamic> e in value.entries)
        e.key: _copyOf(e.value),
    },
    _ => value,
  };

  void _load(QuerySpec spec) {
    _conditions.addAll(spec._filter.conditions);
    _anyOf.addAll(spec._filter.anyOf);
    _joins.addAll(spec._joins);
    _limitValue = spec._limit;
    _offsetValue = spec._offset;
    _orderByField = spec._orderByField;
    _orderDescending = spec._orderDescending;
    _orderNullsLast = spec._orderNullsLast;
    _aggregationBuilder = spec._aggregation;
    _textSearchQuery = spec._textSearchQuery;
    _textSearchField = spec._textSearchField;
  }

  /// [document] as it may be handed to a caller, who may change it: the
  /// stored object stays as it is when the store shares it.
  Map<String, dynamic> _output(Map<String, dynamic> document) =>
      _store.sharesDocuments
      ? shareValue(document) as Map<String, dynamic>
      : document;

  int _applyWindowToCount(int matched) {
    final int afterOffset = (matched - (_offsetValue ?? 0)).clamp(0, matched);
    final int? limitValue = _limitValue;
    return limitValue == null
        ? afterOffset
        : (afterOffset > limitValue ? limitValue : afterOffset);
  }

  /// How many documents in memory can be gone through in the time it takes to
  /// reach one of them through an index.
  static const int _scansPerIndexRead = 200;

  /// Calls [visit] with every matching record (unordered, no offset/limit
  /// applied) until it returns false.
  ///
  /// On the index path candidates are consumed lazily and loaded in chunks,
  /// so a caller that stops early (a `limit` without `orderBy`, `findOne`)
  /// also stops the index scan; [expected] is how many matches it needs. A
  /// store that can hand its documents over synchronously (a database that
  /// keeps every value in memory) is read without an await per document.
  ///
  /// The order is always the same for the same query and data, unless
  /// [anyOrder] says that it does not matter.
  ///
  /// [visitDocument], when given, does the same as [visit] for a caller that
  /// only needs the documents. It is used where that is faster.
  Future<void> _forEachMatching(
    bool Function(DocumentRecord record) visit, {
    bool Function(Map<String, dynamic> document)? visitDocument,
    int? expected,
    bool anyOrder = false,
  }) async {
    final bool Function(Map<String, dynamic>) matches = _matcher();
    final IndexManager? indexManager = _indexManager;
    final Stream<List<String>>? candidates =
        indexManager != null && (_conditions.isNotEmpty || _anyOf.isNotEmpty)
        ? indexManager.candidateIdChunks(
            collection,
            _conditions,
            anyOf: _anyOf,
            expected: expected,
          )
        : null;
    if (candidates != null) {
      final int? size = expected == null ? _store.sizeNow(collection) : null;
      if (size == null ||
          !(anyOrder ||
              indexManager!.readsInIdOrder(
                collection,
                _conditions,
                anyOf: _anyOf,
              ))) {
        await for (final List<String> chunk in candidates) {
          final List<DocumentRecord> records =
              _store.getDocumentsNow(collection, chunk) ??
              await _store.getDocuments(collection, chunk);
          for (final DocumentRecord record in records) {
            if (matches(record.document) && !visit(record)) return;
          }
        }
        return;
      }
      // Going through documents in memory is so fast that an index only
      // helps to find a few of them. Past that many, start over without it.
      final int few = size ~/ _scansPerIndexRead;
      final List<List<String>> chunks = <List<String>>[];
      int found = 0;
      await for (final List<String> chunk in candidates) {
        chunks.add(chunk);
        found += chunk.length;
        if (found > few) break;
      }
      if (found <= few) {
        for (final List<String> chunk in chunks) {
          final List<DocumentRecord> records =
              _store.getDocumentsNow(collection, chunk) ??
              await _store.getDocuments(collection, chunk);
          for (final DocumentRecord record in records) {
            if (matches(record.document) && !visit(record)) return;
          }
        }
        return;
      }
    }
    if (visitDocument != null
        ? _store.walkDocumentsNow(
            collection,
            (Map<String, dynamic> document) =>
                !matches(document) || visitDocument(document),
          )
        : _store.visitDocumentsNow(collection, matches, visit)) {
      return;
    }
    await for (final List<DocumentRecord> records in _store.scanDocuments(
      collection,
    )) {
      for (final DocumentRecord record in records) {
        if (matches(record.document) && !visit(record)) return;
      }
    }
  }

  /// [onMatched] is called with the documents that decide the results: every
  /// match, or the first ones up to the end of the window when the query can
  /// stop there.
  Future<List<DocumentRecord>> _findRecords({
    int? limitOverride,
    void Function(List<DocumentRecord> matched)? onMatched,
  }) async {
    final int? effectiveLimit = limitOverride ?? _limitValue;
    final int effectiveOffset = _offsetValue ?? 0;

    final List<DocumentRecord> matched = [];
    final int? stopAt = _orderByField == null
        ? _stopAfter(effectiveLimit, effectiveOffset)
        : null;

    await _forEachMatching(
      (DocumentRecord record) {
        matched.add(record);
        return stopAt == null || matched.length < stopAt;
      },
      expected: stopAt,
      anyOrder: _orderByField != null,
    );

    onMatched?.call(matched);

    if (_orderByField != null) {
      _sortRecords(matched);
    }

    final int start = effectiveOffset.clamp(0, matched.length);
    int end = matched.length;
    if (effectiveLimit != null && effectiveLimit < end - start) {
      end = start + effectiveLimit;
    }
    return matched.sublist(start, end);
  }

  /// [_matches], prepared for being asked about many documents.
  bool Function(Map<String, dynamic>) _matcher() {
    if (_anyOf.isNotEmpty || _textSearchQuery != null) return _matches;
    final List<bool Function(Map<String, dynamic>)> tests =
        <bool Function(Map<String, dynamic>)>[
          for (final QueryCondition condition in _conditions)
            _tester(condition),
        ];
    switch (tests) {
      case []:
        return (_) => true;
      case [final bool Function(Map<String, dynamic>) only]:
        return only;
      default:
        return (Map<String, dynamic> doc) {
          for (final bool Function(Map<String, dynamic>) test in tests) {
            if (!test(doc)) return false;
          }
          return true;
        };
    }
  }

  /// [_matchesCondition] of [condition], prepared for being asked about many
  /// documents: the comparisons that queries make most, without the detours
  /// that only other values need.
  static bool Function(Map<String, dynamic>) _tester(QueryCondition condition) {
    final String field = condition.field;
    final Object? value = condition.value;
    if (!field.contains('.')) {
      if (value is String && condition.operator == QueryOperator.equals) {
        // A string equals only the same string.
        return (Map<String, dynamic> doc) {
          final Object? stored = doc[field];
          return stored is String && stored == value;
        };
      }
      final bool Function(int)? test = value is int
          ? switch (condition.operator) {
              QueryOperator.equals => (int stored) => stored == value,
              QueryOperator.greaterThan => (int stored) => stored > value,
              QueryOperator.greaterThanOrEqual =>
                (int stored) => stored >= value,
              QueryOperator.lessThan => (int stored) => stored < value,
              QueryOperator.lessThanOrEqual => (int stored) => stored <= value,
              _ => null,
            }
          : null;
      if (test != null) {
        return (Map<String, dynamic> doc) {
          final Object? stored = doc[field];
          return stored is int
              ? test(stored)
              : _matchesCondition(doc, condition);
        };
      }
    }
    return (Map<String, dynamic> doc) => _matchesCondition(doc, condition);
  }

  bool _matches(Map<String, dynamic> doc) {
    if (!_matchesFilter(doc, _conditions, _anyOf)) return false;
    final String? query = _textSearchQuery;
    if (query != null && !_matchesSearch(doc, query.toLowerCase())) {
      return false;
    }
    return true;
  }

  static bool _matchesFilter(
    Map<String, dynamic> doc,
    List<QueryCondition> conditions,
    List<List<QueryFilter>> anyOf,
  ) {
    for (final QueryCondition condition in conditions) {
      if (!_matchesCondition(doc, condition)) return false;
    }
    for (final List<QueryFilter> alternatives in anyOf) {
      bool matched = false;
      for (final QueryFilter filter in alternatives) {
        if (_matchesFilter(doc, filter.conditions, filter.anyOf)) {
          matched = true;
          break;
        }
      }
      if (!matched) return false;
    }
    return true;
  }

  static bool _matchesCondition(
    Map<String, dynamic> doc,
    QueryCondition condition,
  ) {
    final dynamic fieldValue = extractFieldValue(doc, condition.field);
    switch (condition.operator) {
      case QueryOperator.equals:
        return valuesEqual(fieldValue, condition.value);
      case QueryOperator.notEquals:
        return !valuesEqual(fieldValue, condition.value);
      case QueryOperator.greaterThan:
        return compareValues(fieldValue, condition.value) > 0;
      case QueryOperator.greaterThanOrEqual:
        return compareValues(fieldValue, condition.value) >= 0;
      case QueryOperator.lessThan:
        return compareValues(fieldValue, condition.value) < 0;
      case QueryOperator.lessThanOrEqual:
        return compareValues(fieldValue, condition.value) <= 0;
      case QueryOperator.between:
        final dynamic value = condition.value;
        if (value is! List || value.length != 2) {
          throw const QueryException(
            'whereBetween expects a [start, end] pair',
          );
        }
        return compareValues(fieldValue, value[0]) >= 0 &&
            compareValues(fieldValue, value[1]) <= 0;
      case QueryOperator.inList:
        final dynamic values = condition.value;
        if (values is! List) {
          throw const QueryException('whereIn expects a List value');
        }
        return values.any((dynamic v) => valuesEqual(fieldValue, v));
      case QueryOperator.contains:
        if (fieldValue is String && condition.value is String) {
          return fieldValue.contains(condition.value as String);
        }
        if (fieldValue is List) {
          return fieldValue.any((dynamic v) => valuesEqual(v, condition.value));
        }
        return false;
    }
  }

  bool _matchesSearch(Map<String, dynamic> doc, String searchLower) {
    final String? field = _textSearchField;
    if (field != null) {
      final dynamic value = extractFieldValue(doc, field);
      return value != null &&
          value.toString().toLowerCase().contains(searchLower);
    }
    return _searchInMap(doc, searchLower);
  }

  bool _searchInMap(Map<String, dynamic> doc, String searchLower) {
    for (final dynamic value in doc.values) {
      if (value is String && value.toLowerCase().contains(searchLower)) {
        return true;
      }
      if (value is Map<String, dynamic> && _searchInMap(value, searchLower)) {
        return true;
      }
    }
    return false;
  }

  void _sortRecords(List<DocumentRecord> records) {
    final String field = _orderByField!;
    // Each value is looked up once, not for every comparison.
    final List<(Object?, DocumentRecord)> keyed = <(Object?, DocumentRecord)>[
      for (final DocumentRecord record in records)
        (extractFieldValue(record.document, field), record),
    ];
    int byValue(Object? a, Object? b) {
      if (a is int && b is int) {
        final int comparison = a == b ? 0 : (a < b ? -1 : 1);
        return _orderDescending ? -comparison : comparison;
      }
      if (a == null || b == null) {
        if (a == null && b == null) return 0;
        // Null placement is absolute, unaffected by descending order.
        final int nullResult = _orderNullsLast ? 1 : -1;
        return a == null ? nullResult : -nullResult;
      }
      final int comparison = compareValues(a, b);
      return _orderDescending ? -comparison : comparison;
    }

    // Ties go by id, so the order is the same on every run and pages of
    // `offset`/`limit` neither repeat nor skip a document.
    keyed.sort(((Object?, DocumentRecord) a, (Object?, DocumentRecord) b) {
      final int comparison = byValue(a.$1, b.$1);
      return comparison != 0 ? comparison : compareCodePoints(a.$2.id, b.$2.id);
    });
    for (int i = 0; i < keyed.length; i++) {
      records[i] = keyed[i].$2;
    }
  }

  /// Hash join: each joined collection is scanned once and bucketed by its
  /// foreign field value, instead of one sub-query per outer row.
  Future<void> _applyJoins(
    List<Map<String, dynamic>> results, {
    _Expiry? expiry,
  }) async {
    for (final _JoinSpec spec in _joins) {
      final Map<String, List<Map<String, dynamic>>> buckets = {};
      await for (final List<DocumentRecord> records in _store.scanDocuments(
        spec.collection,
      )) {
        for (final DocumentRecord record in records) {
          final dynamic foreignValue = extractFieldValue(
            record.document,
            spec.foreignField,
          );
          if (foreignValue == null) continue;
          expiry?.add(record.expiresAt);
          final String bucketKey = _joinKey(foreignValue);
          buckets
              .putIfAbsent(bucketKey, () => [])
              .add(_output(record.document));
        }
      }
      for (int i = 0; i < results.length; i++) {
        final dynamic localValue = extractFieldValue(
          results[i],
          spec.localField,
        );
        if (localValue == null) continue;
        // Integers beyond 2^53 can share a bucket: compare the values too.
        final List<Map<String, dynamic>> matches = <Map<String, dynamic>>[
          for (final Map<String, dynamic> document
              in buckets[_joinKey(localValue)] ??
                  const <Map<String, dynamic>>[])
            if (valuesEqual(
              extractFieldValue(document, spec.foreignField),
              localValue,
            ))
              document,
        ];
        if (matches.isNotEmpty) {
          results[i] = {...results[i], '_joined_${spec.collection}': matches};
        }
      }
    }
  }

  /// Value-equality join key derived from the index encoding, so `5` joins
  /// with `5.0` and structural values join correctly.
  static String _joinKey(dynamic value) {
    final StringBuffer buffer = StringBuffer();
    for (final int byte in IndexValueCodec.encodeValue(value)) {
      buffer.write(byte.toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}

/// The results of a live query, and what decides whether they are current.
final class WatchedDocuments {
  const WatchedDocuments._(this._documents, this._ids, this._expiresAt);

  final List<Map<String, dynamic>> _documents;

  /// The ids of the documents that decide the results.
  final List<String> _ids;

  /// When the first of the documents read expires.
  final DateTime? _expiresAt;
}

/// Keeps the earliest of the expiries it is given.
final class _Expiry {
  DateTime? first;

  void add(DateTime? expiresAt) {
    if (expiresAt == null) return;
    final DateTime? earliest = first;
    if (earliest == null || expiresAt.isBefore(earliest)) first = expiresAt;
  }
}

/// One listener of [QueryBuilder.watch].
///
/// It observes the changes from before its first run, so a write is either
/// in the results of a run or makes another one follow.
final class _LiveQuery {
  _LiveQuery(this._query, this._controller);

  final QueryBuilder _query;
  final MultiStreamController<List<Map<String, dynamic>>> _controller;

  final List<void Function()> _stops = <void Function()>[];

  /// The documents that decided the last results, or null when unknown.
  Set<String>? _ids;

  /// Whether something changed since the last run started.
  bool _stale = true;
  bool _running = false;
  bool _ended = false;

  Timer? _expiryTimer;
  Timer? _restTimer;

  /// Time since the last run ended, and how long that run took.
  final Stopwatch _rested = Stopwatch();
  Duration _lastRun = Duration.zero;

  /// Runs shorter than this are not spaced out.
  static const Duration _shortRun = Duration(milliseconds: 8);

  /// Longest single wait: what a browser timer can count, and soon enough
  /// to notice that the device's clock was changed.
  static const Duration _longestWait = Duration(minutes: 10);

  void start(void Function() Function(HubObserver observer) observe) {
    _controller
      ..onCancel = _end
      ..onResume = () {
        if (_stale) _run();
      };
    final int prefixLength = _query.collection.length + 1;
    try {
      _stops.add(
        observe(
          HubObserver(
            '${_query.collection}:',
            onEvent: (DatabaseChangeEvent event) {
              if (_affects(event, prefixLength)) _changed();
            },
            onClose: _close,
          ),
        ),
      );
      final Set<String> joined = <String>{
        for (final _JoinSpec join in _query._joins) join.collection,
      };
      for (final String collection in joined) {
        _stops.add(
          observe(
            HubObserver(
              '$collection:',
              onEvent: (DatabaseChangeEvent _) => _changed(),
              onClose: _close,
            ),
          ),
        );
      }
    } catch (error, stack) {
      _controller.addError(error, stack);
      _close();
      return;
    }
    _run();
  }

  bool _affects(DatabaseChangeEvent event, int prefixLength) {
    if (_stale) return true;
    final Set<String>? ids = _ids;
    if (ids == null || ids.contains(event.key.substring(prefixLength))) {
      return true;
    }
    final Object? value = event.value;
    if (value is! Map<String, dynamic>) return false;
    try {
      return _query._matches(value);
    } catch (_) {
      return true; // Running the query reports what is wrong with it.
    }
  }

  void _changed() {
    _stale = true;
    _run();
  }

  /// Runs the query until its results are current.
  Future<void> _run() async {
    if (_running || _ended || _controller.isPaused) return;
    _running = true;
    try {
      // After the caller, which can be a write with more events to publish.
      await null;
      while (_stale && !_ended && !_controller.isPaused) {
        // A slow query is run at most half of the time, however fast the
        // writes come.
        final Duration rest = _lastRun - _rested.elapsed;
        if (_lastRun >= _shortRun && rest > Duration.zero) {
          _restTimer ??= Timer(rest, () {
            _restTimer = null;
            if (_stale) _run();
          });
          return;
        }
        _stale = false;
        // Until this run ends any change counts: it may or may not have read
        // the document as it was before.
        _ids = null;
        _expiryTimer?.cancel();
        _rested
          ..reset()
          ..start();
        final WatchedDocuments found;
        try {
          found = await _query._findWatched();
        } on DatabaseClosedException {
          return; // The stream ends when the database has finished closing.
        } catch (error, stack) {
          if (!_ended) _controller.addError(error, stack);
          continue;
        } finally {
          _lastRun = _rested.elapsed;
          _rested.reset();
        }
        if (_ended) return;
        _ids = found._ids.toSet();
        _awaitExpiry(found._expiresAt);
        _controller.add(found._documents);
      }
    } finally {
      _running = false;
    }
  }

  void _awaitExpiry(DateTime? expiresAt) {
    if (expiresAt == null || _ended) return;
    final Duration left = expiresAt.difference(DateTime.now());
    if (left > _longestWait) {
      _expiryTimer = Timer(_longestWait, () => _awaitExpiry(expiresAt));
      return;
    }
    _expiryTimer = Timer(
      left.isNegative ? Duration.zero : left + const Duration(milliseconds: 1),
      _changed,
    );
  }

  void _end() {
    _ended = true;
    _expiryTimer?.cancel();
    _restTimer?.cancel();
    for (final void Function() stop in _stops) {
      stop();
    }
    _stops.clear();
  }

  void _close() {
    if (_ended) return;
    _end();
    _controller.close();
  }
}

/// The largest integer every platform counts to exactly (2^53 - 1).
const int _maxInt = 9007199254740991;

final class _JoinSpec {
  const _JoinSpec(this.collection, this.localField, this.foreignField);

  final String collection;
  final String localField;
  final String foreignField;
}

/// The terminal operations of a [QueryBuilder].
enum QueryTerminal {
  /// [QueryBuilder.find].
  find,

  /// [QueryBuilder.findOne].
  findOne,

  /// [QueryBuilder.find] for [QueryBuilder.watch]; gives a
  /// [WatchedDocuments].
  watch,

  /// [QueryBuilder.count].
  count,

  /// [QueryBuilder.executeAggregation].
  executeAggregation,

  /// [QueryBuilder.distinct]; the argument is the field.
  distinct,

  /// [QueryBuilder.update]; the argument is the update map.
  update,

  /// [QueryBuilder.delete].
  delete,
}

/// Runs [terminal] of the query described by [spec] somewhere else, with
/// [argument] when the terminal takes one, and returns its result.
typedef QueryRunner =
    Future<Object?> Function(
      QuerySpec spec,
      QueryTerminal terminal,
      Object? argument,
    );

/// The state of a [QueryBuilder] as plain data, which can be sent to
/// another isolate. Rebuilt there with [runQuerySpec].
final class QuerySpec {
  QuerySpec._({
    required this.collection,
    required this._filter,
    required this._joins,
    required this._limit,
    required this._offset,
    required this._orderByField,
    required this._orderDescending,
    required this._orderNullsLast,
    required this._aggregation,
    required this._textSearchQuery,
    required this._textSearchField,
  });

  /// The collection the query targets.
  final String collection;
  final QueryFilter _filter;
  final List<_JoinSpec> _joins;
  final int? _limit;
  final int? _offset;
  final String? _orderByField;
  final bool _orderDescending;
  final bool _orderNullsLast;
  final AggregationBuilder? _aggregation;
  final String? _textSearchQuery;
  final String? _textSearchField;
}

/// Loads [spec] into [query], a fresh builder over the same collection, and
/// runs [terminal] on it.
Future<Object?> runQuerySpec(
  QueryBuilder query,
  QuerySpec spec,
  QueryTerminal terminal,
  Object? argument,
) {
  query._load(spec);
  return switch (terminal) {
    QueryTerminal.find => query.find(),
    QueryTerminal.findOne => query.findOne(),
    QueryTerminal.watch => query._findWatched(),
    QueryTerminal.count => query.count(),
    QueryTerminal.executeAggregation => query.executeAggregation(),
    QueryTerminal.distinct => query.distinct(argument! as String),
    QueryTerminal.update => query.update(argument! as Map<String, dynamic>),
    QueryTerminal.delete => query.delete(),
  };
}
