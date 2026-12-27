/// Secondary index management.
///
/// Index entries live in the SAME [StorageEngine] as documents, under the
/// reserved prefixes defined in `secondary_index.dart`, so a document write
/// and its index maintenance commit atomically through one `writeBatch`.
/// The write pipeline calls [IndexManager.buildIndexOps] with the old and new
/// versions of a document and appends the returned operations to the batch
/// that writes the document itself; no index write happens outside that
/// batch.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../errors/exceptions.dart';
import '../query/query_builder.dart';
import '../storage/storage_engine.dart';
import '../util/byte_key.dart';
import '../util/utf8.dart';
import 'secondary_index.dart';

/// Decodes the stored bytes of the document under [key] into a map, or
/// returns null when the bytes are not a document (for example a raw binary
/// value).
typedef DocumentDecoder =
    Map<String, dynamic>? Function(Uint8List key, Uint8List bytes);

/// Runs [action] while no other write of the database can run.
typedef ExclusiveRunner = Future<T> Function<T>(Future<T> Function() action);

/// Manages secondary indexes stored inside the primary [StorageEngine].
///
/// Contract highlights:
/// - [buildIndexOps] is called inside the write pipeline with the old
///   document (null if new) and returns the index mutations that must be
///   committed atomically with the document write.
/// - [createIndex] backfills from existing data via [StorageEngine.scan].
/// - [candidateIds] returns null when no index can serve the query; an empty
///   set always means "an index was consulted and no document matches".
final class IndexManager {
  /// Creates an index manager over [storage].
  ///
  /// [decodeDocument] converts stored document bytes (as produced by the
  /// facade's serialization, after any decryption) back into a map; it is
  /// used for backfill during [createIndex].
  ///
  /// [exclusive] serializes index definition changes and backfill chunks
  /// with the database's write pipeline; without it they run unguarded,
  /// which is only safe when nothing else writes concurrently.
  ///
  /// [decodeLiveDocument] is [decodeDocument] that returns null for a
  /// document that has expired: it no longer holds its unique values.
  /// [onExpired] receives the keys of those that [checkUnique] came across,
  /// to be deleted later: until then, every check that finds them again has
  /// to load them.
  IndexManager({
    required this._storage,
    required this._decodeDocument,
    DocumentDecoder? decodeLiveDocument,
    ExclusiveRunner? exclusive,
    this._onExpired,
  }) : _decodeLiveDocument = decodeLiveDocument ?? _decodeDocument,
       _exclusive = exclusive ?? _unguarded;

  static const int _backfillBatchSize = 500;

  static Future<T> _unguarded<T>(Future<T> Function() action) => action();

  final StorageEngine _storage;
  final DocumentDecoder _decodeDocument;
  final DocumentDecoder _decodeLiveDocument;
  final ExclusiveRunner _exclusive;
  final void Function(List<String> keys)? _onExpired;

  /// Loaded definitions keyed by `collection NUL fieldSpec`.
  final Map<String, IndexDefinition> _indexes = {};

  /// Keys of [_indexes] still being backfilled. Writes maintain them, but
  /// no query uses one: it would miss the documents not reached yet.
  final Set<String> _building = {};

  static String _key(String collection, String fieldSpec) =>
      '$collection\u0000$fieldSpec';

  /// Loads index definitions persisted in storage metadata keys.
  Future<void> loadIndexes() async {
    final Uint8List? end = IndexKeyCodec.prefixUpperBound(indexMetaPrefix);
    await for (final KeyValue pair in _storage.scan(
      startKey: indexMetaPrefix,
      endKey: end,
    )) {
      final Uint8List tail = Uint8List.sublistView(
        pair.key,
        indexMetaPrefix.length,
      );
      final int split = tail.indexOf(0x00);
      if (split < 0) {
        throw CorruptionException('Malformed index metadata key', path: null);
      }
      final String collection = decodeUtf8(
        Uint8List.sublistView(tail, 0, split),
      );
      final String fieldSpec = decodeUtf8(
        Uint8List.sublistView(tail, split + 1),
      );
      final IndexDefinition definition = IndexDefinition(
        collection: collection,
        fields: fieldSpec.split(fieldSpecSeparator),
        unique: _isUnique(pair.value),
      );
      _indexes[_key(collection, fieldSpec)] = definition;
    }
  }

  static bool _isUnique(Uint8List metadata) {
    try {
      final Object? value = jsonDecode(decodeUtf8(metadata));
      return value is Map<String, dynamic> && value['unique'] == true;
    } on FormatException {
      return false;
    }
  }

  /// Creates a single-field index on [field] of [collection] and backfills
  /// it from every existing document.
  Future<void> createIndex(String collection, String field) =>
      createCompoundIndex(collection, [field]);

  /// Creates a compound index over [fields] of [collection], in significance
  /// order, and backfills it from every existing document.
  ///
  /// Throws [QueryException] when the index already exists or a name is
  /// invalid. Dotted paths address nested fields.
  ///
  /// A [unique] index throws [UniqueConstraintException] when two documents
  /// already have the same values, unless [verify] is false.
  Future<void> createCompoundIndex(
    String collection,
    List<String> fields, {
    bool unique = false,
    bool verify = true,
  }) async {
    validateCollectionName(collection);
    final IndexDefinition definition = IndexDefinition(
      collection: collection,
      fields: fields,
      unique: unique,
    );
    final String mapKey = _key(collection, definition.fieldSpec);

    // Register under the pipeline lock so every write from now on maintains
    // the index, and clear postings a crashed dropIndex may have left.
    await _exclusive(() async {
      if (_indexes.containsKey(mapKey)) {
        throw QueryException('Index ${definition.name} already exists');
      }
      _indexes[mapKey] = definition;
      _building.add(mapKey);
    });
    // Called under the pipeline lock before every step that writes.
    bool ensureNotDropped() {
      if (!identical(_indexes[mapKey], definition)) {
        throw QueryException(
          'Index ${definition.name} was dropped while it was being created',
        );
      }
      return true;
    }

    try {
      await _deletePostings(definition, ensureNotDropped);
      await _backfill(definition, ensureNotDropped);
      if (unique && verify) await _verifyUnique(definition);
      await _exclusive(() async {
        ensureNotDropped();
        await _storage.put(
          IndexKeyCodec.metaKey(definition),
          utf8.encode(
            jsonEncode(<String, Object?>{
              'fields': fields,
              if (unique) 'unique': true,
            }),
          ),
        );
        _building.remove(mapKey);
      });
    } catch (_) {
      await _exclusive(() async {
        // Not when it was dropped and is being created again by someone else.
        if (identical(_indexes[mapKey], definition)) {
          _indexes.remove(mapKey);
          _building.remove(mapKey);
        }
      });
      rethrow;
    }
  }

  /// Whether [definition] has been built, so that it holds for every
  /// document.
  bool isComplete(IndexDefinition definition) =>
      !_building.contains(_key(definition.collection, definition.fieldSpec));

  /// Drops the index over [fields] of [collection] and deletes all of its
  /// postings and metadata.
  ///
  /// The metadata key goes first, in the same step that stops maintenance:
  /// a crash midway can leave orphaned postings (ignored, and cleared by a
  /// later [createCompoundIndex]) but never an index that reloads with
  /// postings missing.
  Future<void> dropIndex(String collection, List<String> fields) async {
    final IndexDefinition definition = IndexDefinition(
      collection: collection,
      fields: fields,
    );
    final String mapKey = _key(collection, definition.fieldSpec);
    await _exclusive(() async {
      if (!_indexes.containsKey(mapKey)) {
        throw QueryException('Index ${definition.name} does not exist');
      }
      await _storage.delete(IndexKeyCodec.metaKey(definition));
      _indexes.remove(mapKey);
      _building.remove(mapKey);
    });
    // Created again meanwhile: these are now that index's postings, and
    // creating it already cleared the old ones.
    bool recreated = false;
    await _deletePostings(definition, () {
      recreated = recreated || _indexes.containsKey(mapKey);
      return !recreated;
    });
  }

  /// Deletes every posting of [definition], in chunks.
  ///
  /// [proceed] runs under the pipeline lock before each chunk; it throws or
  /// returns false to stop.
  Future<void> _deletePostings(
    IndexDefinition definition,
    bool Function() proceed,
  ) async {
    final Uint8List head = IndexKeyCodec.entryHead(definition);
    final Uint8List? end = IndexKeyCodec.prefixUpperBound(head);
    Future<bool> deleteChunk(List<WriteOp> chunk) => _exclusive(() async {
      if (!proceed()) return false;
      await _storage.writeBatch(chunk);
      return true;
    });

    List<WriteOp> batch = [];
    await for (final KeyValue pair in _storage.scan(
      startKey: head,
      endKey: end,
    )) {
      batch.add(WriteOp.delete(pair.key));
      if (batch.length >= _backfillBatchSize) {
        if (!await deleteChunk(batch)) return;
        batch = [];
      }
    }
    if (batch.isNotEmpty) await deleteChunk(batch);
  }

  /// Whether an index exists whose first field is [field].
  bool hasIndex(String collection, String field) => _indexes.values.any(
    (IndexDefinition d) =>
        d.collection == collection && d.fields.first == field,
  );

  /// All loaded index definitions, optionally restricted to [collection].
  List<IndexDefinition> listIndexes([String? collection]) => _indexes.values
      .where(
        (IndexDefinition d) => collection == null || d.collection == collection,
      )
      .toList();

  /// Whether [checkUnique] has anything to check in [collection].
  bool hasUniqueIndex(String collection) => _indexes.values.any(
    (IndexDefinition d) => d.unique && d.collection == collection,
  );

  /// Throws [UniqueConstraintException] when writing [changes] would leave
  /// two documents of [collection] with the same values in the fields of a
  /// unique index.
  ///
  /// Called INSIDE the write pipeline, before anything is written, with every
  /// document of the batch and what it becomes: null when it is deleted or
  /// has already expired. The batch counts as a whole, so two documents can
  /// swap their values.
  ///
  /// An index still being built is enforced too, against the documents it
  /// has reached. Those it reaches later are checked when it has them all.
  Future<void> checkUnique(
    String collection,
    Map<String, Map<String, dynamic>?> changes,
  ) async {
    for (final IndexDefinition definition in _indexes.values.toList()) {
      if (definition.unique && definition.collection == collection) {
        await _checkUnique(definition, changes);
      }
    }
  }

  Future<void> _checkUnique(
    IndexDefinition definition,
    Map<String, Map<String, dynamic>?> changes,
  ) async {
    // Integers beyond 2^53 can share an encoding without being equal, so
    // every encoding keeps a list, and the values are compared as well.
    final Map<ByteKey, List<(String, List<dynamic>)>> claims =
        <ByteKey, List<(String, List<dynamic>)>>{};

    void check(String id, List<dynamic> values, ByteKey key) =>
        _refuseEqual(definition, id, values, claims[key]);

    for (final MapEntry<String, Map<String, dynamic>?> change
        in changes.entries) {
      final (ByteKey, List<dynamic>)? claim = _claim(definition, change.value);
      if (claim == null) continue;
      check(change.key, claim.$2, claim.$1);
      (claims[claim.$1] ??= <(String, List<dynamic>)>[]).add((
        change.key,
        claim.$2,
      ));
    }
    if (claims.isEmpty) return;

    final Uint8List documentPrefix = utf8.encode('${definition.collection}:');
    final List<String> expired = <String>[];
    await for (final KeyValue pair in _storage.scanRanges(<KeyRange>[
      for (final ByteKey key in claims.keys) _postingsOf(key.bytes),
    ])) {
      final String id = IndexKeyCodec.docIdFromEntryKey(definition, pair.key);
      // Changed by this same batch: what it becomes was checked above.
      if (changes.containsKey(id)) continue;
      final Uint8List key =
          (BytesBuilder()
                ..add(documentPrefix)
                ..add(utf8.encode(id)))
              .takeBytes();
      final Uint8List? stored = await _storage.get(key);
      if (stored == null) continue;
      final Map<String, dynamic>? document = _decodeLiveDocument(key, stored);
      if (document == null) expired.add('${definition.collection}:$id');
      final (ByteKey, List<dynamic>)? taken = _claim(definition, document);
      if (taken != null) check(id, taken.$2, taken.$1);
    }
    if (expired.isNotEmpty) _onExpired?.call(expired);
  }

  /// Throws when one of [others] has the same [values] as the document [id].
  static void _refuseEqual(
    IndexDefinition definition,
    String id,
    List<dynamic> values,
    List<(String, List<dynamic>)>? others,
  ) {
    if (others == null) return;
    for (final (String other, List<dynamic> taken) in others) {
      bool same = true;
      for (int i = 0; i < values.length && same; i++) {
        same = valuesEqual(values[i], taken[i]);
      }
      if (same) {
        throw UniqueConstraintException(
          'Document "$other" cannot be stored: "$id" has the same values '
          'in the unique index ${definition.name}',
          collection: definition.collection,
          fields: definition.fields,
          id: other,
          existingId: id,
        );
      }
    }
  }

  /// Throws [UniqueConstraintException] when two documents have the same
  /// values in the unique [definition], whose postings are all there.
  ///
  /// Every write has been checked against those postings since the last one
  /// was added, so only documents that were equal then can be equal now. One
  /// pass over the postings finds them next to each other; whether they still
  /// are is then asked with writes held back.
  Future<void> _verifyUnique(IndexDefinition definition) async {
    final Uint8List head = IndexKeyCodec.entryHead(definition);
    final Uint8List documentPrefix = utf8.encode('${definition.collection}:');

    /// Of the documents [ids], which share an encoding, those that hold it.
    Future<List<String>> check(List<String> ids) => _exclusive(() async {
      final List<Uint8List> keys = <Uint8List>[
        for (final String id in ids)
          (BytesBuilder()
                ..add(documentPrefix)
                ..add(utf8.encode(id)))
              .takeBytes(),
      ];
      final List<Uint8List?> stored = await _storage.getMany(keys);
      final Map<ByteKey, List<(String, List<dynamic>)>> claims =
          <ByteKey, List<(String, List<dynamic>)>>{};
      final List<String> holders = <String>[];
      for (int i = 0; i < ids.length; i++) {
        final Uint8List? bytes = stored[i];
        if (bytes == null) continue;
        final (ByteKey, List<dynamic>)? claim = _claim(
          definition,
          _decodeLiveDocument(keys[i], bytes),
        );
        if (claim == null) continue;
        final List<(String, List<dynamic>)> same = claims[claim.$1] ??=
            <(String, List<dynamic>)>[];
        _refuseEqual(definition, ids[i], claim.$2, same);
        same.add((ids[i], claim.$2));
        holders.add(ids[i]);
      }
      return holders;
    });

    Uint8List? current; // The encoded values of [ids].
    List<String> ids = <String>[];
    await for (final List<KeyValue> pairs in _storage.scanChunks(
      startKey: head,
      endKey: IndexKeyCodec.prefixUpperBound(head),
    )) {
      for (final KeyValue pair in pairs) {
        final int end = IndexKeyCodec.endOfValues(
          definition,
          pair.key,
          head.length,
        );
        if (end < 0) continue;
        final Uint8List values = Uint8List.sublistView(pair.key, 0, end);
        if (current == null || compareBytes(current, values) != 0) {
          if (ids.length > 1) await check(ids);
          current = values;
          ids = <String>[];
        }
        ids.add(IndexValueCodec.decodeDocIdAt(pair.key, end));
        if (ids.length >= _backfillBatchSize) ids = await check(ids);
      }
    }
    if (ids.length > 1) await check(ids);
  }

  /// The values [document] holds in the unique [definition] and their
  /// encoding, or null when it holds none.
  static (ByteKey, List<dynamic>)? _claim(
    IndexDefinition definition,
    Map<String, dynamic>? document,
  ) {
    if (document == null) return null;
    final List<dynamic> values = <dynamic>[
      for (final String field in definition.fields)
        extractFieldValue(document, field),
    ];
    if (values.contains(null)) return null;
    return (ByteKey(_encoded(definition, values)), values);
  }

  /// Head of the postings of [definition] whose first values are [values].
  static Uint8List _encoded(IndexDefinition definition, List<dynamic> values) {
    final BytesBuilder out = BytesBuilder()
      ..add(IndexKeyCodec.entryHead(definition));
    for (final dynamic value in values) {
      IndexValueCodec.writeValue(out, value);
    }
    return out.toBytes();
  }

  /// The postings of the documents whose values, one per field, are encoded
  /// as [encoded]: the next byte is the document id tag.
  static KeyRange _postingsOf(Uint8List encoded) => (
    start: IndexKeyCodec.withSuffix(encoded, IndexValueCodec.docIdTag),
    end: IndexKeyCodec.withSuffix(encoded, IndexValueCodec.docIdTag + 1),
  );

  /// Builds the index mutations for one document write.
  ///
  /// Called INSIDE the write pipeline with the previous version of the
  /// document ([oldDoc], null when the document is new) and the new version
  /// ([newDoc], null when the document is being deleted). The returned
  /// operations MUST be committed in the same [StorageEngine.writeBatch] as
  /// the document itself so a crash can never leave a document invisible to
  /// indexed queries.
  ///
  /// Null or missing indexed fields are indexed under a null marker, so
  /// `whereEquals(field, null)` is servable. Old postings are always removed
  /// when the encoded values change, including in-place mutations of lists
  /// and maps (change detection compares encodings, not object identity).
  Future<List<WriteOp>> buildIndexOps({
    required String collection,
    required String docId,
    Map<String, dynamic>? oldDoc,
    Map<String, dynamic>? newDoc,
  }) async {
    final List<WriteOp> ops = [];
    for (final IndexDefinition definition in _indexes.values) {
      if (definition.collection != collection) continue;

      Uint8List? oldKey;
      if (oldDoc != null) {
        oldKey = IndexKeyCodec.entryKey(definition, [
          for (final String f in definition.fields)
            extractFieldValue(oldDoc, f),
        ], docId);
      }
      Uint8List? newKey;
      if (newDoc != null) {
        newKey = IndexKeyCodec.entryKey(definition, [
          for (final String f in definition.fields)
            extractFieldValue(newDoc, f),
        ], docId);
      }

      if (oldKey != null &&
          newKey != null &&
          compareBytes(oldKey, newKey) == 0) {
        continue; // Indexed values unchanged.
      }
      if (oldKey != null) ops.add(WriteOp.delete(oldKey));
      if (newKey != null) ops.add(WriteOp.put(newKey, Uint8List(0)));
    }
    return ops;
  }

  /// Returns the ids of documents that satisfy the index-servable subset of
  /// [conditions], or null when NO index can serve any of them (the caller
  /// must fall back to a collection scan).
  ///
  /// An empty set is a definitive answer: an index was consulted and no
  /// document matches. The caller must still re-check every condition on the
  /// loaded documents, because an index may serve only a subset of them.
  Future<Set<String>?> candidateIds(
    String collection,
    List<QueryCondition> conditions, {
    List<List<QueryFilter>> anyOf = const <List<QueryFilter>>[],
  }) async {
    final Stream<List<String>>? chunks = candidateIdChunks(
      collection,
      conditions,
      anyOf: anyOf,
    );
    if (chunks == null) return null;
    final Set<String> ids = <String>{};
    await for (final List<String> chunk in chunks) {
      ids.addAll(chunk);
    }
    return ids;
  }

  /// [candidateIds] as a lazy stream of chunks of at most [chunkSize] ids,
  /// in index order and without duplicates, so a caller that needs only the
  /// first few matches stops the index scan early by cancelling. Chunked
  /// because a stream event per id costs more than the lookup it feeds.
  /// Null when no index can serve any of [conditions].
  ///
  /// Every list of [anyOf] is alternatives of which a document must match at
  /// least one. They are used when no index serves [conditions] and one
  /// serves each of the alternatives.
  ///
  /// [expected] is how many matches a query that then stops needs. The first
  /// chunk has that many ids and the next ones more and more, so that the
  /// query does not load many documents for a few matches.
  Stream<List<String>>? candidateIdChunks(
    String collection,
    List<QueryCondition> conditions, {
    List<List<QueryFilter>> anyOf = const <List<QueryFilter>>[],
    int chunkSize = 256,
    int? expected,
  }) {
    final List<_IndexPlan>? plans = _plans(collection, conditions, anyOf);
    return plans == null ? null : _execute(plans, chunkSize, expected);
  }

  /// Whether [candidateIdChunks] gives the documents in the order of their
  /// ids: when all of them have the same values in the index it uses.
  bool readsInIdOrder(
    String collection,
    List<QueryCondition> conditions, {
    List<List<QueryFilter>> anyOf = const <List<QueryFilter>>[],
  }) {
    final List<_IndexPlan>? plans = _plans(collection, conditions, anyOf);
    if (plans == null || plans.length != 1) return false;
    final _IndexPlan plan = plans.single;
    return plan.eqValues.length == plan.definition.fields.length;
  }

  /// The index scans that between them reach every document that satisfies
  /// [conditions] and [anyOf], or null when indexes cannot do it.
  List<_IndexPlan>? _plans(
    String collection,
    List<QueryCondition> conditions,
    List<List<QueryFilter>> anyOf,
  ) {
    final _IndexPlan? plan = _bestPlan(collection, conditions);
    if (plan != null) return <_IndexPlan>[plan];
    for (final List<QueryFilter> alternatives in anyOf) {
      final List<_IndexPlan> all = <_IndexPlan>[];
      bool served = true;
      for (final QueryFilter filter in alternatives) {
        final List<_IndexPlan>? plans = _plans(
          collection,
          filter.conditions,
          filter.anyOf,
        );
        if (plans == null) {
          served = false;
          break;
        }
        all.addAll(plans);
      }
      if (served) return all;
    }
    return null;
  }

  _IndexPlan? _bestPlan(String collection, List<QueryCondition> conditions) {
    if (conditions.isEmpty) return null;
    _IndexPlan? best;
    for (final IndexDefinition definition in _indexes.values) {
      if (definition.collection != collection) continue;
      if (_building.contains(_key(collection, definition.fieldSpec))) continue;
      final _IndexPlan? plan = _plan(definition, conditions);
      if (plan != null && (best == null || plan.consumed > best.consumed)) {
        best = plan;
      }
    }
    return best;
  }

  /// Releases in-memory index state.
  Future<void> close() async {
    _indexes.clear();
    _building.clear();
  }

  // --- internals ---------------------------------------------------------

  /// Builds postings for every existing document of the collection.
  ///
  /// The scan only discovers keys. Each chunk is then re-read and written
  /// under the pipeline lock, so a document changed or deleted while the
  /// backfill runs is indexed by its CURRENT version (or not at all), never
  /// by the stale one the scan saw.
  Future<void> _backfill(
    IndexDefinition definition,
    bool Function() proceed,
  ) async {
    final Uint8List start = utf8.encode('${definition.collection}:');
    final Uint8List? end = IndexKeyCodec.prefixUpperBound(start);
    List<Uint8List> keys = [];

    Future<void> indexChunk(List<Uint8List> chunk) => _exclusive(() async {
      if (!proceed()) return;
      final List<WriteOp> batch = [];
      final List<Uint8List?> values = await _storage.getMany(chunk);
      for (int i = 0; i < chunk.length; i++) {
        final Uint8List key = chunk[i];
        final Uint8List? stored = values[i];
        if (stored == null) continue;
        final Map<String, dynamic>? document = _decodeDocument(key, stored);
        if (document == null) continue;
        final String docId = decodeUtf8(
          Uint8List.sublistView(key, start.length),
        );
        batch.add(
          WriteOp.put(
            IndexKeyCodec.entryKey(definition, [
              for (final String f in definition.fields)
                extractFieldValue(document, f),
            ], docId),
            Uint8List(0),
          ),
        );
      }
      if (batch.isNotEmpty) await _storage.writeBatch(batch);
    });

    await for (final List<KeyValue> pairs in _storage.scanChunks(
      startKey: start,
      endKey: end,
    )) {
      for (final KeyValue pair in pairs) {
        keys.add(pair.key);
        if (keys.length >= _backfillBatchSize) {
          await indexChunk(keys);
          keys = [];
        }
      }
    }
    if (keys.isNotEmpty) await indexChunk(keys);
  }

  _IndexPlan? _plan(
    IndexDefinition definition,
    List<QueryCondition> conditions,
  ) {
    final List<dynamic> eqValues = [];
    int consumed = 0;
    List<dynamic>? inValues;
    _RangeBounds? range;

    for (final String field in definition.fields) {
      final List<QueryCondition> onField = conditions
          .where((QueryCondition c) => c.field == field)
          .toList();
      if (onField.isEmpty) break;

      QueryCondition? eq;
      for (final QueryCondition c in onField) {
        if (c.operator == QueryOperator.equals) {
          eq = c;
          break;
        }
      }
      if (eq != null) {
        eqValues.add(eq.value);
        consumed++;
        continue;
      }

      // Try a single inList condition.
      QueryCondition? inCond;
      for (final QueryCondition c in onField) {
        if (c.operator == QueryOperator.inList) {
          inCond = c;
          break;
        }
      }
      if (inCond != null) {
        final dynamic values = inCond.value;
        if (values is! List) {
          throw const QueryException('whereIn expects a List value');
        }
        inValues = values;
        consumed++;
      } else {
        // Merge every range-style condition on this field.
        final _RangeBounds bounds = _RangeBounds();
        bool any = false;
        for (final QueryCondition c in onField) {
          bool used = true;
          switch (c.operator) {
            case QueryOperator.greaterThan:
              bounds.tightenLower(c.value, inclusive: false);
            case QueryOperator.greaterThanOrEqual:
              bounds.tightenLower(c.value, inclusive: true);
            case QueryOperator.lessThan:
              bounds.tightenUpper(c.value, inclusive: false);
            case QueryOperator.lessThanOrEqual:
              bounds.tightenUpper(c.value, inclusive: true);
            case QueryOperator.between:
              final dynamic v = c.value;
              if (v is! List || v.length != 2) {
                throw const QueryException(
                  'whereBetween expects a [start, end] pair',
                );
              }
              bounds.tightenLower(v[0], inclusive: true);
              bounds.tightenUpper(v[1], inclusive: true);
            case QueryOperator.equals:
            case QueryOperator.notEquals:
            case QueryOperator.inList:
            case QueryOperator.contains:
              used = false;
          }
          if (used) {
            any = true;
            consumed++;
          }
        }
        if (!any) break;
        range = bounds;
      }
      break; // Only the component after the equality prefix can be non-equal.
    }

    if (consumed == 0) return null;
    return _IndexPlan(
      definition: definition,
      eqValues: eqValues,
      inValues: inValues,
      range: range,
      consumed: consumed,
    );
  }

  static bool _isIn(KeyRange range, Uint8List key) =>
      ByteKey.compareBytes(key, range.start) >= 0 &&
      ByteKey.compareBytes(key, range.end) < 0;

  Stream<List<String>> _execute(
    List<_IndexPlan> plans,
    int chunkSize,
    int? expected,
  ) async* {
    final List<KeyRange> ranges = <KeyRange>[];
    final List<IndexDefinition> definitions = <IndexDefinition>[];
    for (final _IndexPlan plan in plans) {
      for (final KeyRange range in _ranges(plan)) {
        ranges.add(range);
        definitions.add(plan.definition);
      }
    }

    int size = expected == null
        ? chunkSize
        : expected.clamp(1, chunkSize).toInt();
    // One snapshot for all the ranges: a document that moves from one to
    // another meanwhile is found in the one it was in. The postings come in
    // the order of the ranges, so the range of each one is known.
    final Set<String> seen = <String>{};
    List<String> chunk = <String>[];
    int range = -1;
    int headLength = 0;
    await for (final List<KeyValue> postings in _storage.scanRangeChunks(
      ranges,
      limitHint: expected,
    )) {
      // All the postings of one list are in the same range.
      final int before = range;
      if (range < 0) range = 0;
      while (!_isIn(ranges[range], postings.first.key)) {
        range++;
      }
      final IndexDefinition definition = definitions[range];
      if (range != before) {
        headLength = IndexKeyCodec.entryHead(definition).length;
      }
      for (final KeyValue pair in postings) {
        final String id = IndexKeyCodec.docIdFromEntryKey(
          definition,
          pair.key,
          headLength: headLength,
        );
        if (!seen.add(id)) continue;
        chunk.add(id);
        if (chunk.length >= size) {
          yield chunk;
          chunk = <String>[];
          size = (size * 4).clamp(1, chunkSize).toInt();
        }
      }
    }
    if (chunk.isNotEmpty) yield chunk;
  }

  /// The parts of the index that [plan] reads.
  List<KeyRange> _ranges(_IndexPlan plan) {
    final IndexDefinition definition = plan.definition;

    // All postings whose leading components equal [values] exactly.
    KeyRange equality(List<dynamic> values) {
      final Uint8List b = _encoded(definition, values);
      if (values.length == definition.fields.length) return _postingsOf(b);
      // Next byte is a value tag; excludes 0xFF string continuations.
      return (
        start: IndexKeyCodec.withSuffix(b, IndexValueCodec.tagNull),
        end: IndexKeyCodec.withSuffix(b, IndexValueCodec.valueTagUpperBound),
      );
    }

    final List<dynamic>? inValues = plan.inValues;
    if (inValues != null) {
      return <KeyRange>[
        for (final dynamic value in inValues)
          equality(<dynamic>[...plan.eqValues, value]),
      ];
    }

    final _RangeBounds? range = plan.range;
    if (range == null) return <KeyRange>[equality(plan.eqValues)];

    final Uint8List b = _encoded(definition, plan.eqValues);
    Uint8List startKey;
    if (range.lower == _RangeBounds.unset) {
      startKey = b;
    } else {
      final Uint8List withValue = _encoded(definition, <dynamic>[
        ...plan.eqValues,
        range.lower,
      ]);
      // An inexact bound (an integer beyond 2^53) shares its encoding with
      // neighbours, so it is always scanned inclusively; the exact re-filter
      // of loaded documents applies the real bound.
      startKey = range.lowerInclusive || !isExactlyEncodable(range.lower)
          ? withValue
          : IndexKeyCodec.withSuffix(
              withValue,
              IndexValueCodec.boundarySentinel,
            );
    }
    Uint8List endKey;
    if (range.upper == _RangeBounds.unset) {
      endKey = IndexKeyCodec.withSuffix(b, IndexValueCodec.boundarySentinel);
    } else {
      final Uint8List withValue = _encoded(definition, <dynamic>[
        ...plan.eqValues,
        range.upper,
      ]);
      endKey = range.upperInclusive || !isExactlyEncodable(range.upper)
          ? IndexKeyCodec.withSuffix(
              withValue,
              IndexValueCodec.boundarySentinel,
            )
          : withValue;
    }
    return <KeyRange>[(start: startKey, end: endKey)];
  }
}

final class _IndexPlan {
  _IndexPlan({
    required this.definition,
    required this.eqValues,
    required this.inValues,
    required this.range,
    required this.consumed,
  });

  final IndexDefinition definition;
  final List<dynamic> eqValues;
  final List<dynamic>? inValues;
  final _RangeBounds? range;
  final int consumed;
}

final class _RangeBounds {
  /// Sentinel meaning "no bound" (null is a legal bound value).
  static const Object unset = _Unset();

  dynamic lower = unset;
  bool lowerInclusive = true;
  dynamic upper = unset;
  bool upperInclusive = true;

  void tightenLower(dynamic value, {required bool inclusive}) {
    if (lower == unset || compareValues(value, lower) > 0) {
      lower = value;
      lowerInclusive = inclusive;
    } else if (compareValues(value, lower) == 0 && !inclusive) {
      lowerInclusive = false;
    }
  }

  void tightenUpper(dynamic value, {required bool inclusive}) {
    if (upper == unset || compareValues(value, upper) < 0) {
      upper = value;
      upperInclusive = inclusive;
    } else if (compareValues(value, upper) == 0 && !inclusive) {
      upperInclusive = false;
    }
  }
}

final class _Unset {
  const _Unset();
}
