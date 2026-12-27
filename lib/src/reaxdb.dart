/// The ReaxDB database facade.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' show Random, max, min;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'collection.dart';
import 'core/cache/memory_store.dart';
import 'core/cache/multi_level_cache.dart';
import 'core/encryption/encryption_config.dart';
import 'core/encryption/encryption_engine.dart';
import 'core/encryption/encryption_type.dart';
import 'core/encryption/key_derivation.dart';
import 'core/errors/exceptions.dart';
import 'core/indexing/index_manager.dart';
import 'core/indexing/secondary_index.dart';
import 'core/logging/log_level.dart';
import 'core/logging/log_output.dart';
import 'core/logging/logger.dart';
import 'core/logging/redaction.dart';
import 'core/query/document_store.dart';
import 'core/query/query_builder.dart';
import 'core/storage/storage_engine.dart';
import 'core/storage/sync_mode.dart';
import 'core/streams/reactive_stream.dart';
import 'core/transactions/transaction_manager.dart';
import 'core/util/copy_on_write.dart';
import 'core/util/record_codec.dart' show Crc32;
import 'core/util/utf8.dart';
import 'core/util/value_codec.dart';
import 'core/util/varint.dart';
import 'domain/entities/database_entity.dart';
import 'import_report.dart';
import 'legacy/legacy_migration.dart';
import 'platform/database_host.dart';
import 'platform/host.dart';
import 'platform/isolates.dart';
import 'simple_api.dart';

part 'reaxdb_backup.dart';
part 'reaxdb_background.dart';

/// How [ReaxDB.open] reacts to a ReaxDB 1.x database in the target directory.
///
/// A 1.x directory is recognised by [LegacyMigration.detect]; see
/// `MIGRATION.md` for the full upgrade guide.
enum LegacyMigrationMode {
  /// Refuse to open and explain how to migrate.
  ///
  /// The default. Finding 1.x files throws [SchemaVersionException] with a
  /// message naming the exact call to make, including the encrypted case.
  /// ReaxDB never rewrites a user's data without being asked to.
  detect,

  /// Migrate the 1.x database in place on open.
  ///
  /// The original files are preserved in a backup directory (never deleted),
  /// the data is written into a fresh 2.0 database at the same path, and the
  /// [MigrationReport] — including any anomaly warnings — is logged at info
  /// level before [ReaxDB.open] returns.
  automatic,

  /// Ignore 1.x files entirely.
  ///
  /// The 2.0 engine opens at the same path and sees an empty database; the
  /// 1.x files are left untouched on disk.
  off,
}

/// A ReaxDB database instance.
///
/// ## The single write pipeline (class invariant)
///
/// EVERY mutation this class performs — [put], [putBatch], [delete],
/// [deleteBatch], typed collection writes, query-driven `update`/`delete`,
/// TTL reclamation and post-commit maintenance for transactions — flows
/// through one private method, `_applyMutations`. That method applies, in
/// this exact order:
///
/// 1. build the write ops: the document/value op plus every secondary index
///    op returned by `IndexManager.buildIndexOps`;
/// 2. `StorageEngine.writeBatch(ops)` — the WAL append inside it is the
///    DURABILITY POINT; nothing observable happens before it succeeds;
/// 3. optional durability escalation for a per-write sync override;
/// 4. cache update or invalidation (plaintext record envelopes only, never
///    ciphertext, and never before step 2 — a failed write can therefore
///    never leave a phantom cache entry);
/// 5. change-event publication on the [ChangeStreamHub].
///
/// No other code path in this library writes to the storage engine on behalf
/// of a user mutation. Transactions are the one two-phase case: the
/// transaction manager owns the atomic batch (steps 1-2 for the document
/// values), and this class runs index maintenance, cache invalidation and
/// event publication from the returned [CommitResult] immediately afterwards.
/// Index updates for transactional writes are therefore durable in a second
/// batch that follows the commit, not in the same one; see `MIGRATION.md`.
///
/// ## Key space
///
/// Keys are UTF-8 byte strings. Byte `0x00` is reserved as the first byte of
/// ReaxDB's internal key space (secondary index postings and index
/// metadata), so a user key must not start with it; such keys are rejected
/// with [InvalidKeyException]. Documents addressed by the query layer use the
/// `collection:id` key shape.
final class ReaxDB {
  ReaxDB._({
    required this._path,
    required this._storage,
    required this._cache,
    required this._transactions,
    required this._indexes,
    required this._encryption,
    required this._hub,
    required this._logger,
    required this._syncMode,
    required this._site,
    required this._header,
    required this._memory,
    required this._reopen,
  });

  /// Instances open in this isolate, keyed by canonical directory path.
  static final Map<String, ReaxDB> _instances = <String, ReaxDB>{};

  /// Name of the on-disk lock file inside a database directory.
  static const String lockFileName = databaseLockFileName;

  /// Name of the database header file inside a database directory.
  static const String headerFileName = databaseHeaderFileName;

  /// The proxy of a database whose engine runs in a background isolate
  /// (`ReaxDB.open(background: true)`): it has no engine of its own, so the
  /// engine fields below stay unset. See `reaxdb_background.dart`.
  ReaxDB._background({
    required this._path,
    required this._hub,
    required this._logger,
    required this._syncMode,
    required this._header,
    required this._memory,
  });

  final String _path;
  // Late: a background proxy has none of these (see [ReaxDB._background]).
  late final DatabaseEngine _storage;
  late final ReaxCache _cache;
  late final TransactionManager _transactions;
  late final IndexManager _indexes;
  late final EncryptionEngine _encryption;
  final ChangeStreamHub _hub;
  final ReaxLogger _logger;
  final SyncMode _syncMode;
  late final DatabaseSite _site;

  /// Every user entry, decoded, when opened with `keepInMemory: true`.
  final MemoryStore? _memory;

  /// Opens this database again with the same options and [encryption].
  late final Future<ReaxDB> Function(
    EncryptionConfig encryption,
    List<LogOutput> outputs,
  )
  _reopen;

  /// Receives the keys and plaintext envelopes (null for a delete) of every
  /// applied mutation, in commit order, when a background engine mirrors
  /// this database's values into the caller's isolate.
  void Function(List<String> keys, List<Uint8List?> envelopes)? _onApplied;

  _DatabaseHeader _header;
  bool _closed = false;
  bool _closing = false;
  bool _keepLogOutputs = false;
  Future<void>? _closeFuture;

  /// Serializes pipeline writes against snapshot operations (export,
  /// compaction, flush, close) so a snapshot scan can never race a
  /// compaction that deletes the files it is reading.
  final _Mutex _ioMutex = _Mutex();

  /// Futures for work accepted but not yet finished, drained by [close].
  final Set<Future<void>> _inFlight = <Future<void>>{};

  /// Storage reads in flight per key, and the keys written while one was.
  /// See [get].
  final Map<String, int> _pendingReads = <String, int>{};
  final Set<String> _dirtyReads = <String>{};

  late final DocumentStore _documentStore = _FacadeDocumentStore(this);

  // -- opening ------------------------------------------------------------

  /// Opens (or creates) the database stored in the directory [path].
  ///
  /// [encryption] selects the cipher applied to stored values; see
  /// [EncryptionConfig]. For a passphrase configuration a random PBKDF2 salt
  /// is generated on first open and persisted in the database header
  /// together with the iteration count, so later opens derive the same key.
  ///
  /// [syncMode] is the default durability level of every write;
  /// [SyncMode.full] fsyncs the write-ahead log before a write is
  /// acknowledged. Individual writes may request a stronger mode.
  ///
  /// [schemaVersion] is recorded in the header. Opening a database whose
  /// stored version is HIGHER than [schemaVersion] throws
  /// [SchemaVersionException] (no downgrades). Opening one whose stored
  /// version is lower runs [onUpgrade] with the stored and requested
  /// versions and the open database, then records the new version; when no
  /// [onUpgrade] is supplied an upgrade throws [SchemaVersionException]
  /// rather than silently reinterpreting old data.
  ///
  /// With [keepInMemory] every value is also kept decoded in memory, like a
  /// Hive box. Reads ([get], [getSync], [exists], [scan], [keys], queries)
  /// are then served from memory without disk access or decoding; writes
  /// still go to the write-ahead log first and keep the same durability.
  /// Opening loads every entry, so it takes longer and memory use grows with
  /// the data. Values read are copies: changing one never changes the
  /// stored value. The record cache is not used in this mode.
  ///
  /// With [background] the engine (write-ahead log, LSM tree, flushes and
  /// compactions, encryption, cache, indexes and transactions) runs in a
  /// background isolate of its own, and this isolate only exchanges
  /// messages with it. Long flushes and compactions then never block the
  /// calling isolate, which matters for a Flutter UI. The API and its
  /// behaviour are the same; each call costs a round trip between isolates
  /// (a few microseconds). With [keepInMemory] the values are kept in THIS
  /// isolate, so [get], [getSync], [exists], [scan] and [keys] never wait
  /// for the engine. Callbacks ([onUpgrade], [logOutputs]) run in this
  /// isolate. See "Background isolate" in `ADVANCED.md`.
  ///
  /// Throws [DatabaseLockedException] when the same path is already open in
  /// this isolate or locked by another process.
  ///
  /// ## ReaxDB 1.x databases
  ///
  /// [legacyMigration] decides what happens when the directory holds a
  /// database written by ReaxDB 1.x; the default
  /// [LegacyMigrationMode.detect] refuses to open and explains how to
  /// migrate. [legacyEncryptionKey] is the raw key string that was passed to
  /// the 1.x `ReaxDB.open(..., encryptionKey: ...)`, and is needed only to
  /// migrate an encrypted 1.x database.
  ///
  /// ## ReaxDB 1.x call shape (deprecated)
  ///
  /// The [config] and [encryptionKey] parameters exist so 1.x code keeps
  /// compiling; they are mapped onto the 2.0 options and will be removed in
  /// 3.0. When [config] is supplied its values win over the 2.0 defaults for
  /// the knobs that still exist, so do not mix it with the 2.0 parameters it
  /// covers. The 1.x POSITIONAL database name is accepted by [openLegacy]
  /// instead of here, because Dart does not allow a method to take both an
  /// optional positional parameter and named ones. See `MIGRATION.md`.
  static Future<ReaxDB> open({
    required String path,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    SyncMode syncMode = SyncMode.full,
    int memtableSizeBytes = 4 * 1024 * 1024,
    int cacheMaxEntries = 10000,
    int cacheMaxMemoryBytes = 64 * 1024 * 1024,
    Duration? cacheDefaultTtl,
    int changeStreamBufferSize = ChangeStreamHub.defaultMaxBufferedEvents,
    bool keepInMemory = false,
    bool background = false,
    LogLevel logLevel = LogLevel.warning,
    List<LogOutput>? logOutputs,
    String? loggerName,
    IsolationLevel defaultIsolationLevel = IsolationLevel.readCommitted,
    Duration lockTimeout = const Duration(seconds: 10),
    int schemaVersion = 1,
    FutureOr<void> Function(int from, int to, ReaxDB db)? onUpgrade,
    LegacyMigrationMode legacyMigration = LegacyMigrationMode.detect,
    String? legacyEncryptionKey,
    @Deprecated(
      'Use the 2.0 named parameters of ReaxDB.open (syncMode, '
      'memtableSizeBytes, cacheMaxEntries, ...). Removed in 3.0.',
    )
    // ignore: deprecated_member_use_from_same_package
    DatabaseConfig? config,
    @Deprecated(
      'Use encryption: EncryptionConfig.aes256FromPassphrase(passphrase: ...) '
      'or EncryptionConfig.aes256(key: ...). Removed in 3.0.',
    )
    String? encryptionKey,
  }) {
    // A browser has no isolates: the engine runs in the page.
    if ((background || debugOpenInBackground) && databaseHost.hasIsolates) {
      return _BackgroundReaxDB.open(
        _BackgroundOptions(
          path: path,
          encryption: encryption,
          syncMode: syncMode,
          memtableSizeBytes: memtableSizeBytes,
          cacheMaxEntries: cacheMaxEntries,
          cacheMaxMemoryBytes: cacheMaxMemoryBytes,
          cacheDefaultTtl: cacheDefaultTtl,
          changeStreamBufferSize: changeStreamBufferSize,
          keepInMemory: keepInMemory,
          logLevel: logLevel,
          loggerName: loggerName,
          defaultIsolationLevel: defaultIsolationLevel,
          lockTimeout: lockTimeout,
          schemaVersion: schemaVersion,
          hasUpgrade: onUpgrade != null,
          legacyMigration: legacyMigration,
          legacyEncryptionKey: legacyEncryptionKey,
          config: config,
          encryptionKey: encryptionKey,
        ),
        logOutputs: logOutputs,
        onUpgrade: onUpgrade,
      );
    }
    return _openLocal(
      path: path,
      encryption: encryption,
      syncMode: syncMode,
      memtableSizeBytes: memtableSizeBytes,
      cacheMaxEntries: cacheMaxEntries,
      cacheMaxMemoryBytes: cacheMaxMemoryBytes,
      cacheDefaultTtl: cacheDefaultTtl,
      changeStreamBufferSize: changeStreamBufferSize,
      keepInMemory: keepInMemory,
      logLevel: logLevel,
      logOutputs: logOutputs,
      loggerName: loggerName,
      defaultIsolationLevel: defaultIsolationLevel,
      lockTimeout: lockTimeout,
      schemaVersion: schemaVersion,
      onUpgrade: onUpgrade,
      legacyMigration: legacyMigration,
      legacyEncryptionKey: legacyEncryptionKey,
      // ignore: deprecated_member_use_from_same_package
      config: config,
      // ignore: deprecated_member_use_from_same_package
      encryptionKey: encryptionKey,
    );
  }

  /// [open] with the engine in this isolate.
  static Future<ReaxDB> _openLocal({
    required String path,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    SyncMode syncMode = SyncMode.full,
    int memtableSizeBytes = 4 * 1024 * 1024,
    int cacheMaxEntries = 10000,
    int cacheMaxMemoryBytes = 64 * 1024 * 1024,
    Duration? cacheDefaultTtl,
    int changeStreamBufferSize = ChangeStreamHub.defaultMaxBufferedEvents,
    bool keepInMemory = false,
    LogLevel logLevel = LogLevel.warning,
    List<LogOutput>? logOutputs,
    String? loggerName,
    IsolationLevel defaultIsolationLevel = IsolationLevel.readCommitted,
    Duration lockTimeout = const Duration(seconds: 10),
    int schemaVersion = 1,
    FutureOr<void> Function(int from, int to, ReaxDB db)? onUpgrade,
    LegacyMigrationMode legacyMigration = LegacyMigrationMode.detect,
    String? legacyEncryptionKey,
    // ignore: deprecated_member_use_from_same_package
    DatabaseConfig? config,
    String? encryptionKey,
  }) {
    return _guardIo(path, () async {
      if (schemaVersion < 1) {
        throw SchemaVersionException(
          'schemaVersion must be at least 1 (got $schemaVersion)',
          expectedVersion: schemaVersion,
        );
      }
      final EncryptionConfig effectiveEncryption = _resolveLegacyEncryption(
        // ignore: deprecated_member_use_from_same_package
        config: config,
        encryptionKey: encryptionKey,
        encryption: encryption,
      );
      // ignore: deprecated_member_use_from_same_package
      final _TuningOverrides tuning = _TuningOverrides.from(config);
      final SyncMode effectiveSyncMode = tuning.syncMode ?? syncMode;
      final int effectiveMemtableSizeBytes =
          tuning.memtableSizeBytes ?? memtableSizeBytes;
      final int effectiveCacheMaxEntries =
          tuning.cacheMaxEntries ?? cacheMaxEntries;

      final String canonical = _canonicalize(path);
      // Checked before the first await, so a second open issued while the
      // first is still open fails even if the first is being closed.
      if (_instances.containsKey(canonical)) {
        throw DatabaseLockedException(
          'Database at "$canonical" is already open in this isolate. Close the '
          'existing ReaxDB instance before opening it again.',
          path: canonical,
        );
      }
      await databaseHost.prepare(path, canonical);

      // The 1.x check runs before the lock is taken because an automatic
      // migration opens a 2.0 database at this very path through the public
      // API, which acquires the lock itself.
      final MigrationReport? migrationReport = await _handleLegacyDatabase(
        canonical: canonical,
        mode: legacyMigration,
        legacyEncryptionKey: legacyEncryptionKey,
        encryption: effectiveEncryption,
      );

      final DatabaseSite site = await databaseHost.acquire(canonical);
      ReaxLogger? logger;
      DatabaseEngine? storage;
      try {
        logger = ReaxLogger(
          level: logLevel,
          outputs: logOutputs,
          name: loggerName ?? p.basename(canonical),
        );

        _DatabaseHeader header = await _DatabaseHeader.load(
          canonical,
          site,
          effectiveEncryption,
          schemaVersion,
        );

        // PBKDF2 runs on a background isolate: hundreds of milliseconds to
        // seconds of key derivation must not freeze a Flutter UI.
        final EncryptionEngine engine = await EncryptionEngine.create(
          effectiveEncryption,
          kdfSalt: header.kdfSalt,
        );
        final Uint8List? keyCheck = header.keyCheck;
        if (keyCheck != null && !engine.verifyKeyCheck(keyCheck)) {
          throw _wrongKey(canonical);
        }

        final ReaxLogger databaseLogger = logger;
        storage = await site.openEngine(
          syncMode: effectiveSyncMode,
          memtableSizeBytes: effectiveMemtableSizeBytes,
          // A flush or compaction that fails after a write is already durable
          // does not fail that write; it is retried and reported here.
          onMaintenanceError: (Object error, StackTrace stack) {
            unawaited(
              databaseLogger.error(
                'Background flush or compaction failed and will be retried',
                error: error,
                stackTrace: stack,
              ),
            );
          },
        );

        if (keyCheck == null && engine.type != EncryptionType.none) {
          // A 2.0.0 database has no key check yet: prove the key against a
          // stored value before writing one, so a wrong key can never be
          // recorded as the right one.
          await for (final KeyValue pair in storage.scan(
            startKey: _userKeySpaceStart,
            limit: 1,
          )) {
            try {
              // Decoding catches a wrong obfuscation key too: XOR has no
              // authentication tag, but garbage is not a record envelope.
              RecordEnvelope.decode(
                engine.decrypt(pair.value, associatedData: pair.key),
              );
            } on ReaxDbException {
              throw _wrongKey(canonical);
            }
          }
          header = header.withKeyCheck(engine.createKeyCheck());
          await header.save(site);
        }

        final ReaxCache cache = ReaxCache(
          maxEntries: effectiveCacheMaxEntries,
          maxMemoryBytes: cacheMaxMemoryBytes,
          defaultTtl: cacheDefaultTtl,
        );

        final _FacadeCommitPipeline pipeline = _FacadeCommitPipeline();
        late final ReaxDB opened;
        final ReaxDB db = opened = ReaxDB._(
          path: canonical,
          storage: storage,
          cache: cache,
          transactions: TransactionManager(
            storageEngine: storage,
            defaultIsolationLevel: defaultIsolationLevel,
            lockTimeout: lockTimeout,
            pipeline: pipeline,
          ),
          indexes: IndexManager(
            storage: storage,
            decodeDocument: (Uint8List key, Uint8List bytes) =>
                _decodeDocumentWith(engine, bytes, key),
            decodeLiveDocument: (Uint8List key, Uint8List bytes) =>
                _decodeDocumentWith(engine, bytes, key, live: true),
            exclusive: pipeline.exclusive,
            onExpired: (List<String> keys) => opened._reclaimLater(keys),
          ),
          encryption: engine,
          hub: ChangeStreamHub(maxBufferedEvents: changeStreamBufferSize),
          logger: logger,
          syncMode: effectiveSyncMode,
          site: site,
          header: header,
          memory: keepInMemory ? MemoryStore() : null,
          reopen: (EncryptionConfig newEncryption, List<LogOutput> outputs) =>
              _openLocal(
                path: path,
                encryption: newEncryption,
                // The values in use, which may come from the 1.x `config`.
                syncMode: effectiveSyncMode,
                memtableSizeBytes: effectiveMemtableSizeBytes,
                cacheMaxEntries: effectiveCacheMaxEntries,
                cacheMaxMemoryBytes: cacheMaxMemoryBytes,
                cacheDefaultTtl: cacheDefaultTtl,
                changeStreamBufferSize: changeStreamBufferSize,
                keepInMemory: keepInMemory,
                logLevel: logLevel,
                logOutputs: outputs,
                loggerName: loggerName,
                defaultIsolationLevel: defaultIsolationLevel,
                lockTimeout: lockTimeout,
                schemaVersion: schemaVersion,
                onUpgrade: onUpgrade,
              ),
        );

        pipeline.attach(db);
        await db._loadMemory();
        await db._indexes.loadIndexes();
        _instances[canonical] = db;

        if (header.schemaVersion != schemaVersion) {
          await db._runUpgrade(header.schemaVersion, schemaVersion, onUpgrade);
        }
        if (migrationReport != null) {
          final String summary = _describeMigration(migrationReport);
          await (migrationReport.isClean
              ? logger.info(summary)
              : logger.warning(summary));
        }
        await logger.info('Database opened at $canonical');
        return db;
      } catch (_) {
        await storage?.close();
        await logger?.close();
        _instances.remove(canonical);
        await site.release();
        rethrow;
      }
    });
  }

  static EncryptionException _wrongKey(String canonical) => EncryptionException(
    'Wrong encryption key or passphrase for the database at "$canonical". '
    'Nothing was read or written with it.',
  );

  /// Runs [action], turning a raw platform error (a `FileSystemException`,
  /// for one) into a [StorageException] so every failure stays a
  /// [ReaxDbException].
  static Future<T> _guardIo<T>(
    String? path,
    Future<T> Function() action,
  ) async {
    try {
      return await action();
    } catch (error) {
      final StorageException? translated = databaseHost.storageError(
        error,
        path,
      );
      if (translated == null) rethrow;
      throw translated;
    }
  }

  /// Stream form of [_guardIo].
  static Stream<T> _guardIoStream<T>(String? path, Stream<T> source) =>
      source.handleError(
        (Object error) => throw databaseHost.storageError(error, path)!,
        test: (dynamic error) =>
            databaseHost.storageError(error as Object, path) != null,
      );

  // -- ReaxDB 1.x migration ------------------------------------------------

  /// Applies [mode] to a possible 1.x database at [canonical].
  ///
  /// Returns the report of an automatic migration, or null when there was
  /// nothing to migrate.
  static Future<MigrationReport?> _handleLegacyDatabase({
    required String canonical,
    required LegacyMigrationMode mode,
    required String? legacyEncryptionKey,
    required EncryptionConfig encryption,
  }) async {
    if (mode == LegacyMigrationMode.off) return null;
    final LegacyDatabaseInfo? legacy = await LegacyMigration.detect(canonical);
    if (legacy == null) return null;
    if (mode == LegacyMigrationMode.detect) {
      throw SchemaVersionException(_legacyDetectedMessage(legacy));
    }
    return LegacyMigration.migrate(
      sourcePath: canonical,
      targetPath: canonical,
      legacyEncryptionKey: legacyEncryptionKey,
      encryption: encryption,
    );
  }

  /// The message [LegacyMigrationMode.detect] throws: it must be enough to
  /// act on without reading the documentation first.
  static String _legacyDetectedMessage(LegacyDatabaseInfo legacy) =>
      'The directory "${legacy.path}" holds a ReaxDB '
      '${legacy.detectedVersion} database '
      '(${legacy.sstableFileCount} SSTable files, ${legacy.walFileCount} WAL '
      'files, about ${legacy.estimatedEntryCount} entries'
      '${legacy.looksEncrypted ? ', and it looks encrypted' : ''}). '
      'ReaxDB 2.0 uses a different on-disk format and will not rewrite your '
      'data without being asked to. Choose one:\n'
      '  1. Migrate once, keeping a backup of the 1.x files:\n'
      '       await ReaxDB.migrateFrom1x(sourcePath: "${legacy.path}");\n'
      '  2. Or migrate on open:\n'
      '       ReaxDB.open(path: "${legacy.path}", legacyMigration: '
      'LegacyMigrationMode.automatic)\n'
      '${legacy.looksEncrypted ? '  Because the 1.x database is encrypted, '
                'also pass the ORIGINAL 1.x key as legacyEncryptionKey: "..." '
                'and the NEW configuration in encryption:.\n' : ''}'
      '  3. Or ignore the 1.x files and start empty at this path:\n'
      '       ReaxDB.open(path: "${legacy.path}", legacyMigration: '
      'LegacyMigrationMode.off)\n'
      'Migration never deletes the 1.x files; they are preserved in a backup '
      'directory. See MIGRATION.md.';

  /// One-line summary of [report], logged after an automatic migration.
  static String _describeMigration(MigrationReport report) =>
      'Migrated a ReaxDB 1.x database: ${report.entriesMigrated} entries '
      'migrated, ${report.entriesSkipped} skipped, '
      '${report.tombstonesApplied} tombstones applied in '
      '${report.elapsed.inMilliseconds}ms. Backup: ${report.backupPath}.'
      '${report.warnings.isEmpty ? '' : ' Warnings: '
                '${report.warnings.join('; ')}'}';

  /// Migrates the ReaxDB 1.x database at [sourcePath] into a 2.0 database.
  ///
  /// [targetPath] defaults to [sourcePath] (migration in place). The 1.x
  /// files are never deleted: they are preserved in a backup directory named
  /// in [MigrationReport.backupPath].
  ///
  /// [legacyEncryptionKey] is the raw key string that was passed to the 1.x
  /// `ReaxDB.open(..., encryptionKey: ...)`, and is required only when the
  /// source is encrypted. [encryption] configures the NEW database; the
  /// migrated copy is re-encrypted with the 2.0 scheme (PBKDF2 with a random
  /// per-database salt, AES-256-GCM with a random IV per value). The 1.x key
  /// derivation is used for reading only and never protects new data.
  ///
  /// Migration reproduces faithfully what 1.x wrote. It cannot repair data
  /// that 1.x itself lost or corrupted; anomalies it can see are reported in
  /// [MigrationReport.warnings]. See `MIGRATION.md`.
  static Future<MigrationReport> migrateFrom1x({
    required String sourcePath,
    String? targetPath,
    String? legacyEncryptionKey,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    void Function(int migrated, int total)? onProgress,
  }) => LegacyMigration.migrate(
    sourcePath: sourcePath,
    targetPath: targetPath ?? sourcePath,
    legacyEncryptionKey: legacyEncryptionKey,
    encryption: encryption,
    onProgress: onProgress,
  );

  /// Describes the ReaxDB 1.x database at [path], or null when [path] is not
  /// one (it is already a 2.0 database, empty, or unrecognised).
  static Future<LegacyDatabaseInfo?> inspect1x(String path) =>
      LegacyMigration.detect(path);

  // -- 1.x compatibility ---------------------------------------------------

  /// The ReaxDB 1.x `open` call shape: a positional database name plus
  /// [config], [encryptionKey] and [path].
  ///
  /// Dart does not allow one method to take both an optional positional
  /// parameter and named parameters, so the 1.x shape could not be folded
  /// into [open]. Porting is a one-token edit:
  ///
  /// ```dart
  /// // 1.x
  /// final db = await ReaxDB.open('myapp', config: config, path: 'data');
  /// // 2.0, unchanged semantics
  /// final db = await ReaxDB.openLegacy('myapp', config: config, path: 'data');
  /// // 2.0, preferred
  /// final db = await ReaxDB.open(path: 'data', syncMode: SyncMode.full);
  /// ```
  ///
  /// The directory is `path ?? name`, exactly as in 1.x. [config] and
  /// [encryptionKey] map onto the 2.0 options; see [DatabaseConfig]. An
  /// [encryptionKey] derives a real key (PBKDF2 with a random stored salt),
  /// which is deliberately NOT the 1.x derivation, so this cannot open a 1.x
  /// database in place — migrate it, with [legacyMigration].
  @Deprecated('Use ReaxDB.open(path: ...). Removed in 3.0.')
  static Future<ReaxDB> openLegacy(
    String name, {
    // ignore: deprecated_member_use_from_same_package
    DatabaseConfig? config,
    String? encryptionKey,
    String? path,
    LegacyMigrationMode legacyMigration = LegacyMigrationMode.detect,
    String? legacyEncryptionKey,
  }) => open(
    path: path ?? name,
    loggerName: name,
    legacyMigration: legacyMigration,
    legacyEncryptionKey: legacyEncryptionKey,
    // ignore: deprecated_member_use_from_same_package
    config: config,
    // ignore: deprecated_member_use_from_same_package
    encryptionKey: encryptionKey,
  );

  /// Maps the deprecated 1.x encryption parameters onto an [EncryptionConfig].
  ///
  /// A key given here always derives a real key: PBKDF2-HMAC-SHA256 with a
  /// random salt stored in the database header. This is deliberately NOT what
  /// 1.x did (10,001 rounds of SHA-256 with one hardcoded salt shared by
  /// every database), so a database created this way is not byte-compatible
  /// with 1.x — existing 1.x data must be migrated, not reopened.
  static EncryptionConfig _resolveLegacyEncryption({
    // ignore: deprecated_member_use_from_same_package
    required DatabaseConfig? config,
    required String? encryptionKey,
    required EncryptionConfig encryption,
  }) {
    if (config == null && encryptionKey == null) return encryption;
    if (encryption is! NoEncryptionConfig) {
      throw const UnsupportedApiException(
        'ReaxDB.open was given both the 2.0 encryption: configuration and the '
        'deprecated 1.x config:/encryptionKey: parameters. Pass only '
        'encryption:.',
      );
    }
    // ignore: deprecated_member_use_from_same_package
    final EncryptionType type = config?.encryptionType ?? EncryptionType.none;
    if (type == EncryptionType.none && encryptionKey == null) {
      return const EncryptionConfig.none();
    }
    if (encryptionKey == null || encryptionKey.isEmpty) {
      throw EncryptionException(
        'The 1.x config requested ${type.name} encryption but no '
        'encryptionKey was given. Pass encryption: '
        'EncryptionConfig.aes256FromPassphrase(passphrase: ...) instead.',
      );
    }
    if (type == EncryptionType.obfuscation) {
      return EncryptionConfig.obfuscation(
        key: Uint8List.fromList(utf8.encode(encryptionKey)),
      );
    }
    // A key without an explicit type (or with aes256) means AES-256: 1.x
    // stored plaintext in that case, but silently storing plaintext when the
    // caller handed us a key is not a defensible default.
    return EncryptionConfig.aes256FromPassphrase(passphrase: encryptionKey);
  }

  /// Opens a database with a simplified API and safe defaults.
  ///
  /// Unlike ReaxDB 1.x this NEVER derives an encryption key from [name]; to
  /// encrypt a simple database pass a real [EncryptionConfig]. The
  /// deprecated 1.x [encrypted] flag therefore throws [EncryptionException]
  /// when it is true.
  static Future<SimpleReaxDB> simple(
    String name, {
    String? path,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    SyncMode syncMode = SyncMode.full,
    @Deprecated(
      'Pass encryption: EncryptionConfig.aes256FromPassphrase(passphrase: ...) '
      'instead; the 1.x flag derived the key from the database name. '
      'Removed in 3.0.',
    )
    bool encrypted = false,
  }) => SimpleReaxDB.open(
    name,
    path: path,
    encryption: encryption,
    syncMode: syncMode,
    // ignore: deprecated_member_use_from_same_package
    encrypted: encrypted,
  );

  /// The ReaxDB 1.x shortcut for [simple].
  @Deprecated('Use ReaxDB.simple(name). Removed in 3.0.')
  static Future<SimpleReaxDB> quickStart(String name) => simple(name);

  Future<void> _runUpgrade(
    int from,
    int to,
    FutureOr<void> Function(int from, int to, ReaxDB db)? onUpgrade,
  ) async {
    if (to < from) {
      throw SchemaVersionException(
        'Database at "$_path" was written with schema version $from and '
        'cannot be opened with the older version $to. Export the data with '
        'exportTo() using the newer schema and import it into a fresh '
        'database.',
        storedVersion: from,
        expectedVersion: to,
      );
    }
    if (onUpgrade == null) {
      throw SchemaVersionException(
        'Database at "$_path" is at schema version $from but version $to was '
        'requested and no onUpgrade callback was supplied.',
        storedVersion: from,
        expectedVersion: to,
      );
    }
    await _logger.info('Migrating schema from $from to $to');
    await onUpgrade(from, to, this);
    _header = _header.withSchemaVersion(to);
    await _header.save(_site);
  }

  // -- accessors ----------------------------------------------------------

  /// Absolute path of the database directory.
  String get path => _path;

  /// Schema version currently recorded in the database header.
  int get schemaVersion => _header.schemaVersion;

  /// Default durability level applied to writes.
  SyncMode get syncMode => _syncMode;

  /// Whether [close] has completed.
  bool get isClosed => _closed;

  /// This database's logger. Closed by [close].
  ReaxLogger get logger => _logger;

  /// Metadata describing the EFFECTIVE encryption configuration.
  Map<String, dynamic> get encryptionInfo => _encryption.getMetadata();

  /// Live cache statistics.
  ///
  /// The record cache is not used when the database keeps every value in
  /// memory, so these stay at zero in that mode.
  CacheStatistics get cacheStats => _cache.stats;

  /// Whether this database was opened with `keepInMemory: true`.
  bool get keepsInMemory => _memory != null;

  /// Loads every user entry into [_memory], expired ones included: the
  /// memory store mirrors storage exactly (see [MemoryStore]).
  Future<void> _loadMemory() async {
    final MemoryStore? memory = _memory;
    if (memory != null) await _loadMemoryInto(memory);
  }

  /// Loads every user entry into [memory]; see [_loadMemory].
  Future<void> _loadMemoryInto(MemoryStore memory) async {
    // Oldest data first, so newer versions overwrite older ones and
    // tombstones remove what they delete: no merge, and one await per
    // table instead of one per entry.
    await _guardIo(
      _path,
      () => _storage.forEachOldestFirst((Uint8List key, Uint8List? value) {
        if (key.isEmpty || key[0] == 0x00) return; // index key space
        final String userKey = decodeUtf8(key);
        if (value == null) {
          memory.remove(userKey);
          return;
        }
        // Decrypted now, which also proves the key; decoded on first read.
        final Uint8List envelope = _toEnvelope(value, key);
        memory.putEncoded(
          userKey,
          envelope,
          RecordEnvelope.peekExpiry(envelope),
        );
      }),
    );
  }

  /// Live transaction statistics.
  TransactionStats get transactionStats => _transactions.stats;

  /// Live storage engine counters.
  StorageStats get storageStats => _storage.stats;

  void _ensureOpen() {
    if (_closed || _closing) {
      throw DatabaseClosedException('Database at "$_path" is closed');
    }
  }

  Future<T> _track<T>(Future<T> Function() body) {
    final Future<T> result = body();
    late final Future<void> guard;
    guard = result.then<void>((_) {}, onError: (Object _) {}).whenComplete(() {
      _inFlight.remove(guard);
    });
    _inFlight.add(guard);
    return result;
  }

  // -- keys and values ----------------------------------------------------

  /// Encodes a user key, rejecting the reserved internal key space.
  static Uint8List encodeKey(String key) {
    if (key.isEmpty) {
      throw const InvalidKeyException('Database keys must not be empty');
    }
    final Uint8List bytes = Uint8List.fromList(utf8.encode(key));
    if (bytes[0] == 0x00) {
      throw InvalidKeyException(
        'Key ${Redaction.key(key)} starts with the reserved byte 0x00, which '
        'is used by ReaxDB internal keys',
      );
    }
    return bytes;
  }

  /// Decodes the stored bytes of [keyBytes] into the plaintext record
  /// envelope.
  Uint8List _toEnvelope(Uint8List stored, Uint8List keyBytes) =>
      _decryptStored(_encryption, stored, keyBytes);

  /// Encrypts the plaintext record envelope of [keyBytes] for storage.
  Uint8List _toStored(Uint8List envelope, Uint8List keyBytes) =>
      _encryption.encrypt(envelope, associatedData: keyBytes);

  static Uint8List _decryptStored(
    EncryptionEngine encryption,
    Uint8List stored,
    Uint8List keyBytes,
  ) => encryption.decrypt(stored, associatedData: keyBytes);

  Map<String, dynamic>? _decodeStoredDocument(
    Uint8List stored,
    Uint8List keyBytes,
  ) => _decodeDocumentWith(_encryption, stored, keyBytes);

  /// Decodes a stored document IGNORING its expiry.
  ///
  /// Index postings mirror what is stored, expired or not: an expired
  /// document keeps its postings until it is reclaimed through the write
  /// pipeline, which then removes them. Queries never return expired
  /// documents because they load every candidate through [get].
  ///
  /// With [live] an expired document is null instead.
  static Map<String, dynamic>? _decodeDocumentWith(
    EncryptionEngine encryption,
    Uint8List stored,
    Uint8List keyBytes, {
    bool live = false,
  }) {
    try {
      final StoredRecord record = RecordEnvelope.decode(
        _decryptStored(encryption, stored, keyBytes),
      );
      if (live && _hasPassed(record.expiresAt, DateTime.now())) return null;
      final Object? value = record.value;
      return value is Map<String, dynamic> ? value : null;
    } on ReaxDbException {
      // A non-document value (raw bytes, a string, an index posting) is not
      // an error here: it simply is not indexable.
      return null;
    }
  }

  static bool _hasPassed(DateTime? expiresAt, DateTime now) =>
      expiresAt != null && !now.isBefore(expiresAt);

  // -- reads --------------------------------------------------------------

  /// Reads the value stored under [key], or null when absent or expired.
  ///
  /// An entry whose TTL has elapsed reads as absent and is reclaimed through
  /// the write pipeline (emitting a delete event) before this returns.
  Future<T?> get<T>(String key) async {
    _ensureOpen();
    if (_memory != null) {
      _checkKey(key);
      final MemoryEntry? entry = _memory[key];
      if (entry == null) return null;
      if (entry.expiresAt != null && entry.isExpiredAt(DateTime.now())) {
        await _reclaimExpired(<String>[key]);
        return null;
      }
      return _cast<T>(key, shareValue(entry.value));
    }
    final Uint8List keyBytes = encodeKey(key);
    final DateTime now = DateTime.now();

    final Uint8List? cached = _cache.get(key);
    if (cached != null) {
      final StoredRecord record = RecordEnvelope.decode(cached);
      if (!record.isExpiredAt(now)) return _cast<T>(key, record.value);
      _cache.remove(key);
    }

    final StoredRecord? record = await _readStored(key, keyBytes, now);
    return record == null ? null : _cast<T>(key, record.value);
  }

  /// [get] of every one of [keys], none of them twice, with their expiry.
  /// Not for a database that keeps every value in memory.
  Future<List<StoredRecord?>> _getRecords(List<String> keys) async {
    final DateTime now = DateTime.now();
    final List<StoredRecord?> records = List<StoredRecord?>.filled(
      keys.length,
      null,
    );
    // The indexes of the keys that are not in the cache.
    final List<int> missing = <int>[];
    final List<Uint8List> missingBytes = <Uint8List>[];
    for (int i = 0; i < keys.length; i++) {
      final Uint8List? cached = _cache.get(keys[i]);
      if (cached != null) {
        final StoredRecord record = RecordEnvelope.decode(cached);
        if (!record.isExpiredAt(now)) {
          records[i] = record;
          continue;
        }
        _cache.remove(keys[i]);
      }
      missing.add(i);
      missingBytes.add(encodeKey(keys[i]));
    }
    if (missing.isEmpty) return records;

    final List<String> expired = <String>[];
    // As in [_readStored], a write during the read keeps it off the cache.
    for (final int i in missing) {
      _beginRead(keys[i]);
    }
    try {
      final List<Uint8List?> stored = await _guardIo(
        _path,
        () => _storage.getMany(missingBytes),
      );
      for (int j = 0; j < missing.length; j++) {
        final Uint8List? bytes = stored[j];
        if (bytes == null) continue;
        final String key = keys[missing[j]];
        final Uint8List envelope = _toEnvelope(bytes, missingBytes[j]);
        final StoredRecord record = RecordEnvelope.decode(envelope);
        if (record.isExpiredAt(now)) {
          expired.add(key);
          continue;
        }
        if (!_dirtyReads.contains(key)) {
          _cache.put(key, envelope, expiresAt: record.expiresAt);
        }
        records[missing[j]] = record;
      }
      if (expired.isNotEmpty) await _reclaimExpired(expired);
    } finally {
      for (final int i in missing) {
        _endRead(keys[i]);
      }
    }
    return records;
  }

  /// Reads [key] from storage and fills the cache.
  Future<StoredRecord?> _readStored(
    String key,
    Uint8List keyBytes,
    DateTime now,
  ) async {
    // A write that lands while this read is in flight marks the key dirty,
    // and a dirty read never fills the cache: otherwise an older value read
    // here could overwrite the newer one the write just cached.
    _beginRead(key);
    try {
      final Uint8List? stored = await _guardIo(
        _path,
        () => _storage.get(keyBytes),
      );
      if (stored == null) return null;

      final Uint8List envelope = _toEnvelope(stored, keyBytes);
      final StoredRecord record = RecordEnvelope.decode(envelope);
      if (record.isExpiredAt(now)) {
        await _reclaimExpired(<String>[key]);
        return null;
      }
      if (!_dirtyReads.contains(key)) {
        _cache.put(key, envelope, expiresAt: record.expiresAt);
      }
      return record;
    } finally {
      _endRead(key);
    }
  }

  void _beginRead(String key) =>
      _pendingReads[key] = (_pendingReads[key] ?? 0) + 1;

  void _endRead(String key) {
    final int remaining = _pendingReads[key]! - 1;
    if (remaining == 0) {
      _pendingReads.remove(key);
      _dirtyReads.remove(key);
    } else {
      _pendingReads[key] = remaining;
    }
  }

  /// Marks [key] as written for reads that are in flight on it.
  void _markWritten(String key) {
    if (_pendingReads.containsKey(key)) _dirtyReads.add(key);
  }

  /// Reads [key] synchronously, or null when absent or expired.
  ///
  /// Only available when the database keeps every value in memory
  /// (`ReaxDB.open(keepInMemory: true)`); otherwise it throws
  /// [UnsupportedApiException]. Handy in a Flutter `build` method. An
  /// expired entry reads as absent and is reclaimed in the background.
  T? getSync<T>(String key) {
    _ensureOpen();
    final MemoryStore memory = _memoryFor('getSync', 'get');
    _checkKey(key);
    final MemoryEntry? entry = memory[key];
    if (entry == null) return null;
    if (entry.expiresAt != null && entry.isExpiredAt(DateTime.now())) {
      unawaited(_track(() => _reclaimExpired(<String>[key])));
      return null;
    }
    return _cast<T>(key, shareValue(entry.value));
  }

  /// The validation of [encodeKey], without encoding: a key's first UTF-8
  /// byte is 0x00 exactly when its first code unit is 0.
  static void _checkKey(String key) {
    if (key.isEmpty || key.codeUnitAt(0) == 0) encodeKey(key);
  }

  /// Rejects a new key that UTF-8 cannot hold: every lone half of a
  /// surrogate pair is stored as U+FFFD, so two such keys would silently
  /// overwrite each other. Reads and deletes still accept them, for entries
  /// written before 2.8.0.
  static void _checkWritable(String key) {
    if (hasLoneSurrogate(key)) {
      throw InvalidKeyException(
        'Key ${Redaction.key(key)} contains half of a surrogate pair (a '
        'string cut in the middle of an emoji?), which cannot be stored',
      );
    }
  }

  /// Reads several keys, returning null for those absent or expired.
  Future<Map<String, T?>> getBatch<T>(List<String> keys) async {
    _ensureOpen();
    final Map<String, T?> out = <String, T?>{};
    if (_memory != null) {
      for (final String key in keys) {
        out[key] = await get<T>(key);
      }
      return out;
    }
    final List<String> unique = keys.toSet().toList();
    for (int from = 0; from < unique.length; from += _getBatchSize) {
      final List<String> some = unique.sublist(
        from,
        min(from + _getBatchSize, unique.length),
      );
      final List<StoredRecord?> records = await _getRecords(some);
      for (int i = 0; i < some.length; i++) {
        out[some[i]] = _cast<T>(some[i], records[i]?.value);
      }
    }
    return out;
  }

  static const int _getBatchSize = 256;

  /// Whether a live (non-expired) entry exists for [key].
  Future<bool> exists(String key) async {
    _ensureOpen();
    final MemoryStore? memory = _memory;
    if (memory != null) {
      _checkKey(key);
      final MemoryEntry? entry = memory[key];
      return entry != null && !entry.isExpiredAt(DateTime.now());
    }
    final Uint8List keyBytes = encodeKey(key);
    final Uint8List? stored = await _guardIo(
      _path,
      () => _storage.get(keyBytes),
    );
    if (stored == null) return false;
    return !RecordEnvelope.isExpired(
      _toEnvelope(stored, keyBytes),
      DateTime.now(),
    );
  }

  static T? _cast<T>(String key, Object? value) {
    if (value == null) return null;
    if (value is T) return value as T;
    // A list of ints is stored as bytes or as JSON depending on its values;
    // both read back as the `List<int>` that was written.
    if (value is List && <int>[] is T && value.every((Object? v) => v is int)) {
      return List<int>.from(value) as T;
    }
    // The maps and lists read from memory are not those of the SDK, which
    // only shows when asking for one of its classes, such as LinkedHashMap.
    final Object? plain = plainCopy(value);
    if (plain is T) return plain;
    throw SerializationException(
      'Value stored under ${Redaction.key(key)} is a ${plain.runtimeType}, '
      'which is not a $T',
    );
  }

  /// [_cast] for an entry of a scan, whose value cannot be left out: a
  /// stored null needs a nullable [T].
  static T _castEntry<T>(String key, Object? value) {
    final T? cast = _cast<T>(key, value);
    if (cast is T) return cast;
    throw SerializationException(
      'Value stored under ${Redaction.key(key)} is null, which is not a $T. '
      'Scan with a nullable type to read it',
    );
  }

  // -- iteration ----------------------------------------------------------

  /// Streams entries in key order.
  ///
  /// [startKey] is inclusive and [endKey] exclusive; null means unbounded.
  /// [limit] caps the number of entries yielded and [reverse] walks from high
  /// keys to low. Expired entries are skipped (use [purgeExpired] to reclaim
  /// their space). ReaxDB internal keys are never yielded.
  Stream<ReaxEntry<T>> scan<T>({
    String? startKey,
    String? endKey,
    int? limit,
    bool reverse = false,
  }) async* {
    _ensureOpen();
    final Uint8List start = startKey == null
        ? _userKeySpaceStart
        : encodeKey(startKey);
    final Uint8List? end = endKey == null ? null : encodeKey(endKey);
    if (_memory != null) {
      yield* Stream<ReaxEntry<T>>.fromIterable(
        _entriesOf<T>(_memory, startKey, endKey, limit, reverse),
      );
      return;
    }
    yield* _scanRange<T>(start, end, limit, reverse);
  }

  /// Streams every entry whose key starts with [prefix].
  Stream<ReaxEntry<T>> scanPrefix<T>(
    String prefix, {
    int? limit,
    bool reverse = false,
  }) async* {
    _ensureOpen();
    final Uint8List start = encodeKey(prefix);
    if (_memory != null) {
      yield* Stream<ReaxEntry<T>>.fromIterable(
        _entriesOf<T>(
          _memory,
          prefix,
          MemoryStore.prefixUpperBound(prefix),
          limit,
          reverse,
        ),
      );
      return;
    }
    yield* _scanRange<T>(
      start,
      IndexKeyCodec.prefixUpperBound(start),
      limit,
      reverse,
    );
  }

  /// Streams keys in order, optionally restricted to those starting with
  /// [prefix]. Values are not decoded.
  Stream<String> keys({
    String? prefix,
    int? limit,
    bool reverse = false,
  }) async* {
    _ensureOpen();
    final Uint8List start = prefix == null
        ? _userKeySpaceStart
        : encodeKey(prefix);
    final Uint8List? end = prefix == null
        ? null
        : IndexKeyCodec.prefixUpperBound(start);
    final DateTime now = DateTime.now();
    int yielded = 0;
    final MemoryStore? memory = _memory;
    if (memory != null) {
      for (final MemoryEntry entry in memory.snapshot(
        prefix,
        prefix == null ? null : MemoryStore.prefixUpperBound(prefix),
        now: now,
        reverse: reverse,
        limit: limit,
      )) {
        yield entry.key;
      }
      return;
    }
    await for (final List<KeyValue> pairs in _guardIoStream(
      _path,
      _storage.scanChunks(startKey: start, endKey: end, reverse: reverse),
    )) {
      for (final KeyValue pair in pairs) {
        if (RecordEnvelope.isExpired(_toEnvelope(pair.value, pair.key), now)) {
          continue;
        }
        if (limit != null && yielded >= limit) return;
        yielded++;
        yield decodeUtf8(pair.key);
      }
    }
  }

  /// Returns the entries with keys in `[startKey, endKey)`.
  Future<List<ReaxEntry<T>>> range<T>(
    String startKey,
    String endKey, {
    int? limit,
    bool reverse = false,
  }) async => _memory != null
      ? scanSync<T>(
          startKey: startKey,
          endKey: endKey,
          limit: limit,
          reverse: reverse,
        ).toList()
      : scan<T>(
          startKey: startKey,
          endKey: endKey,
          limit: limit,
          reverse: reverse,
        ).toList();

  /// [scan] without waiting: the entries straight from memory.
  ///
  /// ```dart
  /// for (final entry in db.scanSync<Map<String, dynamic>>()) {
  ///   print('${entry.key}: ${entry.value['name']}');
  /// }
  /// ```
  ///
  /// Entries are read as the loop reaches them, so stopping early costs
  /// nothing. Writing to the database inside the loop is fine: entries not
  /// reached yet are found as they are then. For the entries of one moment
  /// use `scanSync().toList()`, or [scan].
  ///
  /// Like [getSync], it is only available when the database keeps every
  /// value in memory (`ReaxDB.open(keepInMemory: true)`); otherwise it
  /// throws [UnsupportedApiException].
  Iterable<ReaxEntry<T>> scanSync<T>({
    String? startKey,
    String? endKey,
    int? limit,
    bool reverse = false,
  }) {
    _ensureOpen();
    final MemoryStore memory = _memoryFor('scanSync', 'scan');
    if (startKey != null) _checkKey(startKey);
    if (endKey != null) _checkKey(endKey);
    return _entriesNow<T>(memory, startKey, endKey, limit, reverse);
  }

  /// [scanPrefix] without waiting: the entries whose key starts with
  /// [prefix], straight from memory. See [scanSync].
  Iterable<ReaxEntry<T>> scanPrefixSync<T>(
    String prefix, {
    int? limit,
    bool reverse = false,
  }) {
    _ensureOpen();
    final MemoryStore memory = _memoryFor('scanPrefixSync', 'scanPrefix');
    _checkKey(prefix);
    return _entriesNow<T>(
      memory,
      prefix,
      MemoryStore.prefixUpperBound(prefix),
      limit,
      reverse,
    );
  }

  MemoryStore _memoryFor(String method, String instead) =>
      _memory ??
      (throw UnsupportedApiException(
        '$method needs a database opened with keepInMemory: true. Use '
        '$instead, which works in both modes.',
      ));

  Iterable<ReaxEntry<T>> _entriesNow<T>(
    MemoryStore memory,
    String? start,
    String? end,
    int? limit,
    bool reverse,
  ) {
    return _EntriesNow<T>(
      this,
      memory.entries(start, end, reverse: reverse),
      limit == null ? null : max(0, limit),
    );
  }

  /// The entries as they are now, like a storage engine scan.
  static Iterable<ReaxEntry<T>> _entriesOf<T>(
    MemoryStore memory,
    String? start,
    String? end,
    int? limit,
    bool reverse,
  ) => memory
      .snapshot(start, end, now: DateTime.now(), reverse: reverse, limit: limit)
      .map(_entryOf<T>);

  static ReaxEntry<T> _entryOf<T>(MemoryEntry entry) => ReaxEntry<T>(
    key: entry.key,
    value: _castEntry<T>(entry.key, shareValue(entry.value)),
    expiresAt: entry.expiresAt,
  );

  /// First byte of the user key space; everything below it is reserved.
  static final Uint8List _userKeySpaceStart = Uint8List.fromList(const <int>[
    0x01,
  ]);

  Stream<ReaxEntry<T>> _scanRange<T>(
    Uint8List start,
    Uint8List? end,
    int? limit,
    bool reverse,
  ) async* {
    final DateTime now = DateTime.now();
    int yielded = 0;
    await for (final List<KeyValue> pairs in _guardIoStream(
      _path,
      _storage.scanChunks(startKey: start, endKey: end, reverse: reverse),
    )) {
      for (final KeyValue pair in pairs) {
        final Uint8List envelope = _toEnvelope(pair.value, pair.key);
        final StoredRecord record = RecordEnvelope.decode(envelope);
        if (record.isExpiredAt(now)) continue;
        if (limit != null && yielded >= limit) return;
        yielded++;
        final String key = decodeUtf8(pair.key);
        yield ReaxEntry<T>(
          key: key,
          value: _castEntry<T>(key, record.value),
          expiresAt: record.expiresAt,
        );
      }
    }
  }

  // -- the single write pipeline -----------------------------------------

  /// The one place that mutates storage on behalf of a user write.
  ///
  /// See the class dartdoc for the ordering invariant this method enforces.
  ///
  /// Returns how many mutations were applied (a TTL reclamation whose key
  /// was rewritten in the meantime is skipped).
  Future<int> _applyMutations(
    List<_Mutation> mutations, {
    SyncMode? sync,
  }) async {
    if (mutations.isEmpty) return 0;
    return _ioMutex.run(() async {
      final List<WriteOp> ops = <WriteOp>[];
      final List<_Mutation> applied = <_Mutation>[];
      final DateTime now = DateTime.now();

      // 1. Build the batch: value ops plus secondary index maintenance.
      final MemoryStore? memory = _memory;
      final Map<String, Map<String, Map<String, dynamic>?>> unique =
          <String, Map<String, Map<String, dynamic>?>>{};
      for (final _Mutation mutation in mutations) {
        final Uint8List keyBytes = encodeKey(mutation.key);
        final _DocumentAddress? address = _DocumentAddress.parse(mutation.key);
        final bool indexed =
            address != null &&
            _indexes.listIndexes(address.collection).isNotEmpty;
        // The previous value, from memory when every value is kept there.
        final MemoryEntry? remembered = memory?[mutation.key];
        final Uint8List? stored =
            memory == null && (indexed || mutation.onlyIfExpired)
            ? await _storage.get(keyBytes)
            : null;

        if (mutation.onlyIfExpired) {
          // TTL reclamation re-checks under the pipeline lock: a fresh value
          // written since the expired one was observed must survive.
          final bool stillExpired = memory != null
              ? remembered != null && remembered.isExpiredAt(now)
              : stored != null &&
                    RecordEnvelope.isExpired(
                      _toEnvelope(stored, keyBytes),
                      now,
                    );
          if (!stillExpired) continue;
        }

        if (indexed) {
          final Object? rememberedValue = remembered?.value;
          ops.addAll(
            await _indexes.buildIndexOps(
              collection: address.collection,
              docId: address.id,
              oldDoc: memory != null
                  ? (rememberedValue is Map<String, dynamic>
                        ? rememberedValue
                        : null)
                  : stored == null
                  ? null
                  : _decodeStoredDocument(stored, keyBytes),
              newDoc: mutation.storedDocument,
            ),
          );
          if (_indexes.hasUniqueIndex(address.collection)) {
            (unique[address.collection] ??=
                    <String, Map<String, dynamic>?>{})[address.id] =
                _hasPassed(mutation.expiresAt, now)
                ? null
                : mutation.storedDocument;
          }
        }
        ops.add(
          mutation.isDelete
              ? WriteOp.delete(keyBytes)
              : WriteOp.put(keyBytes, _toStored(mutation.envelope!, keyBytes)),
        );
        applied.add(mutation);
      }
      if (applied.isEmpty) return 0;
      await _checkUnique(unique);

      // 2. Durability point.
      await _guardIo(_path, () => _storage.writeBatch(ops));
      _transactions.noteExternalWrites(<String>[
        for (final _Mutation mutation in applied) mutation.key,
      ]);

      // 3. Optional per-write durability escalation.
      //
      // The batch is applied whatever happens here, so a failed fsync is
      // reported only after the steps below: otherwise the cache would keep
      // the old value while scans return the new one.
      Object? syncError;
      StackTrace? syncStack;
      if (sync != null && sync.index > _syncMode.index) {
        try {
          await _guardIo(_path, () => _storage.syncTo(sync));
        } catch (error, stack) {
          syncError = error;
          syncStack = stack;
        }
      }

      // 4. Cache, only now that the data is durable.
      _onApplied?.call(
        <String>[for (final _Mutation mutation in applied) mutation.key],
        <Uint8List?>[
          for (final _Mutation mutation in applied) mutation.envelope,
        ],
      );
      if (memory != null) {
        for (final _Mutation mutation in applied) {
          if (mutation.isDelete) {
            memory.remove(mutation.key);
          } else {
            // The envelope, decoded on first read: memory then holds exactly
            // what a read from disk would return, and never the caller's own
            // object.
            memory.putEncoded(
              mutation.key,
              mutation.envelope!,
              mutation.expiresAt,
            );
          }
        }
      }
      for (final _Mutation mutation in applied) {
        if (memory != null) break;
        _markWritten(mutation.key);
        if (mutation.isDelete) {
          _cache.remove(mutation.key);
        } else {
          _cache.put(
            mutation.key,
            mutation.envelope!,
            expiresAt: mutation.expiresAt,
          );
        }
      }

      // 5. Change events, only after the durability point.
      for (final _Mutation mutation in applied) {
        if (!_hub.isWatched(mutation.key)) continue;
        _hub.publish(
          DatabaseChangeEvent(
            type: mutation.isDelete ? ChangeType.delete : ChangeType.put,
            key: mutation.key,
            value: mutation.storedValue,
            timestamp: now,
          ),
        );
      }
      if (syncError != null) Error.throwWithStackTrace(syncError, syncStack!);
      return applied.length;
    });
  }

  /// Stores [value] under [key].
  ///
  /// [ttl] (relative) or [expiresAt] (absolute) make the entry expire; when
  /// both are given [expiresAt] wins. [sync] overrides the database's sync
  /// mode for this write when it is stronger than the default.
  ///
  /// Throws [InvalidKeyException] for a reserved or empty key and
  /// [SerializationException] when [value] cannot be encoded.
  Future<void> put(
    String key,
    Object? value, {
    Duration? ttl,
    DateTime? expiresAt,
    SyncMode? sync,
  }) {
    _ensureOpen();
    return _track(
      () => _applyMutations(<_Mutation>[
        _Mutation.put(key, value, _resolveExpiry(ttl, expiresAt)),
      ], sync: sync),
    );
  }

  /// Stores every pair of [entries] in one atomic batch.
  Future<void> putBatch(
    Map<String, Object?> entries, {
    Duration? ttl,
    DateTime? expiresAt,
    SyncMode? sync,
  }) {
    _ensureOpen();
    final DateTime? expiry = _resolveExpiry(ttl, expiresAt);
    return _track(
      () => _applyMutations(<_Mutation>[
        for (final MapEntry<String, Object?> e in entries.entries)
          _Mutation.put(e.key, e.value, expiry),
      ], sync: sync),
    );
  }

  /// [putBatch] for documents that each keep their own expiry.
  Future<void> _putRecords(String collection, List<DocumentRecord> records) {
    _ensureOpen();
    return _track(
      () => _applyMutations(<_Mutation>[
        for (final DocumentRecord record in records)
          _Mutation.put(
            '$collection:${record.id}',
            record.document,
            record.expiresAt,
          ),
      ]),
    );
  }

  /// Imports [entries] (key/value pairs from any source) in atomic batches
  /// of [batchSize], and returns what happened.
  ///
  /// Meant for moving data in from elsewhere: another database, a JSON
  /// file, SharedPreferences. The source is read as a stream, so memory use
  /// stays at about one batch whatever its size. Each batch is written
  /// atomically with the database's sync mode.
  ///
  /// An entry whose key is invalid, whose value cannot be stored or that a
  /// unique index refuses does not stop the import: its batch is retried one
  /// entry at a time, and the entry is reported in [ImportReport.failures].
  /// Any other error (a full
  /// disk, a closed database) stops the import and is thrown; the batches
  /// written before it stay written.
  ///
  /// With [skipExisting], entries whose key already holds a value are left
  /// alone and counted as skipped. Without it they are overwritten, so an
  /// import that was interrupted can simply be run again.
  ///
  /// [onProgress] is called after every batch with the report so far.
  Future<ImportReport> importEntries(
    Stream<MapEntry<String, Object?>> entries, {
    int batchSize = 500,
    bool skipExisting = false,
    void Function(ImportReport progress)? onProgress,
  }) async {
    _ensureOpen();
    if (batchSize < 1) {
      throw ArgumentError.value(batchSize, 'batchSize', 'must be at least 1');
    }
    final Stopwatch clock = Stopwatch()..start();
    int imported = 0;
    int skipped = 0;
    int failed = 0;
    final List<ImportFailure> failures = <ImportFailure>[];

    void fail(String key, Object error) {
      failed++;
      if (failures.length < ImportReport.maxRecordedFailures) {
        failures.add(ImportFailure(key, error));
      }
    }

    ImportReport report() => ImportReport(
      imported: imported,
      skipped: skipped,
      failed: failed,
      failures: List<ImportFailure>.unmodifiable(failures),
      elapsed: clock.elapsed,
    );

    List<MapEntry<String, Object?>> batch = <MapEntry<String, Object?>>[];
    // Keys in [batch]. For skipExisting, a repeated key has to wait until
    // the first one is known to be stored.
    final Set<String> batchKeys = <String>{};

    Future<void> flush() async {
      batchKeys.clear();
      if (batch.isEmpty) return;
      final List<MapEntry<String, Object?>> pending = batch;
      batch = <MapEntry<String, Object?>>[];
      try {
        // A key repeated in the source keeps its last value, as a sequence
        // of puts would.
        await putBatch(<String, Object?>{
          for (final MapEntry<String, Object?> e in pending) e.key: e.value,
        });
        imported += pending.length;
      } on ReaxDbException catch (error) {
        if (error is! InvalidKeyException &&
            error is! SerializationException &&
            error is! UniqueConstraintException) {
          rethrow;
        }
        // Find the entries that cannot be stored; write the others.
        for (final MapEntry<String, Object?> e in pending) {
          try {
            await put(e.key, e.value);
            imported++;
          } on InvalidKeyException catch (entryError) {
            fail(e.key, entryError);
          } on SerializationException catch (entryError) {
            fail(e.key, entryError);
          } on UniqueConstraintException catch (entryError) {
            fail(e.key, entryError);
          }
        }
      }
      onProgress?.call(report());
    }

    await for (final MapEntry<String, Object?> entry in entries) {
      if (skipExisting) {
        try {
          if (batchKeys.contains(entry.key)) await flush();
          if (await exists(entry.key)) {
            skipped++;
            continue;
          }
          batchKeys.add(entry.key);
        } on InvalidKeyException catch (error) {
          fail(entry.key, error);
          continue;
        }
      }
      batch.add(entry);
      if (batch.length >= batchSize) await flush();
    }
    await flush();
    return report();
  }

  /// Removes [key]. Deleting an absent key is a no-op that still emits an
  /// event, because the post-state (absent) is what observers care about.
  Future<void> delete(String key, {SyncMode? sync}) {
    _ensureOpen();
    return _track(
      () => _applyMutations(<_Mutation>[_Mutation.delete(key)], sync: sync),
    );
  }

  /// Removes every key in [keys] in one atomic batch.
  Future<void> deleteBatch(List<String> keys, {SyncMode? sync}) {
    _ensureOpen();
    return _track(
      () => _applyMutations(<_Mutation>[
        for (final String key in keys) _Mutation.delete(key),
      ], sync: sync),
    );
  }

  static DateTime? _resolveExpiry(Duration? ttl, DateTime? expiresAt) {
    if (expiresAt != null) return expiresAt;
    if (ttl != null) return DateTime.now().add(ttl);
    return null;
  }

  /// Deletes those of [keys] that are STILL expired when the pipeline
  /// reaches them, returning how many were deleted.
  Future<int> _reclaimExpired(List<String> keys) => _applyMutations(<_Mutation>[
    for (final String key in keys) _Mutation.deleteIfExpired(key),
  ]);

  /// [_reclaimExpired] once the write in progress, which found [keys], is
  /// done. A failure changes nothing: whoever finds them next tries again.
  void _reclaimLater(List<String> keys) {
    if (_closed || _closing) return;
    unawaited(
      _track(() async {
        for (int i = 0; i < keys.length; i += _reclaimBatchSize) {
          await _reclaimExpired(
            keys.sublist(
              i,
              i + _reclaimBatchSize > keys.length
                  ? keys.length
                  : i + _reclaimBatchSize,
            ),
          );
        }
      }).then<void>((_) {}, onError: (Object _) {}),
    );
  }

  /// Removes every entry whose TTL has elapsed and returns how many were
  /// reclaimed. Expired entries already read as absent; this reclaims their
  /// storage eagerly instead of waiting for the next read of each key.
  Future<int> purgeExpired() {
    _ensureOpen();
    return _track(() async {
      final DateTime now = DateTime.now();
      final List<String> expired = <String>[];
      await for (final KeyValue pair in _storage.scan(
        startKey: _userKeySpaceStart,
      )) {
        if (RecordEnvelope.isExpired(_toEnvelope(pair.value, pair.key), now)) {
          expired.add(decodeUtf8(pair.key));
        }
      }
      int reclaimed = 0;
      for (int i = 0; i < expired.length; i += _reclaimBatchSize) {
        final List<String> chunk = expired.sublist(
          i,
          i + _reclaimBatchSize > expired.length
              ? expired.length
              : i + _reclaimBatchSize,
        );
        reclaimed += await _reclaimExpired(chunk);
      }
      return reclaimed;
    });
  }

  static const int _reclaimBatchSize = 500;

  // -- transactions -------------------------------------------------------

  /// Runs [body] in an ACID transaction, committing on success.
  ///
  /// The whole write set, together with the secondary index maintenance it
  /// implies, is applied in ONE atomic batch inside the write pipeline, so a
  /// crash can never leave a committed document without its index postings,
  /// and no plain [put] can interleave between validation and the write.
  /// Cache updates and change events follow the commit before any other
  /// write runs.
  ///
  /// Retries on [TransactionConflictException] and [DeadlockException] up to
  /// [maxAttempts] times; any other error aborts and propagates.
  ///
  /// The default isolation level is [IsolationLevel.readCommitted], which
  /// does NOT prevent lost updates: two concurrent read-modify-write
  /// transactions on the same key can both commit and one increment is
  /// lost. Use [IsolationLevel.serializable] (or [compareAndSwap]) for
  /// read-modify-write logic; see `ADVANCED.md`.
  Future<T> transaction<T>(
    Future<T> Function(ReaxTransaction tx) body, {
    IsolationLevel? isolationLevel,
    int maxAttempts = 3,
  }) {
    _ensureOpen();
    return _track(
      () => _guardIo(
        _path,
        () => _transactions.runTransaction<T>(
          (Transaction tx) => body(ReaxTransaction._(this, tx)),
          isolationLevel: isolationLevel,
          maxAttempts: maxAttempts,
        ),
      ),
    );
  }

  /// Refuses a batch that breaks a unique index, before any of it is written.
  /// [changes] are its documents, by collection and id.
  Future<void> _checkUnique(
    Map<String, Map<String, Map<String, dynamic>?>> changes,
  ) async {
    for (final MapEntry<String, Map<String, Map<String, dynamic>?>> entry
        in changes.entries) {
      await _guardIo(_path, () => _indexes.checkUnique(entry.key, entry.value));
    }
  }

  /// Index operations for a transaction's write set, built inside the
  /// pipeline from the committed values that preceded it.
  Future<List<WriteOp>> _transactionIndexOps(
    List<AppliedOperation> applied,
  ) async {
    final List<WriteOp> ops = <WriteOp>[];
    final Map<String, Map<String, Map<String, dynamic>?>> unique =
        <String, Map<String, Map<String, dynamic>?>>{};
    for (final AppliedOperation op in applied) {
      final _DocumentAddress? address = _DocumentAddress.parse(op.key);
      if (address == null || _indexes.listIndexes(address.collection).isEmpty) {
        continue;
      }
      final Uint8List keyBytes = encodeKey(op.key);
      final Uint8List? newBytes = op.newValue;
      ops.addAll(
        await _indexes.buildIndexOps(
          collection: address.collection,
          docId: address.id,
          oldDoc: op.oldValue == null
              ? null
              : _decodeStoredDocument(op.oldValue!, keyBytes),
          newDoc: newBytes == null
              ? null
              : _decodeStoredDocument(newBytes, keyBytes),
        ),
      );
      if (_indexes.hasUniqueIndex(address.collection)) {
        (unique[address.collection] ??=
            <String, Map<String, dynamic>?>{})[address.id] = newBytes == null
            ? null
            : _decodeDocumentWith(_encryption, newBytes, keyBytes, live: true);
      }
    }
    await _checkUnique(unique);
    return ops;
  }

  /// Cache and change-event maintenance for a durable commit. Runs inside
  /// the write pipeline, before any other write.
  void _afterTransactionCommit(CommitResult result) {
    final DateTime now = DateTime.now();
    final List<DatabaseChangeEvent> events = <DatabaseChangeEvent>[];
    final List<String>? mirroredKeys = _onApplied == null ? null : <String>[];
    final List<Uint8List?> mirrored = <Uint8List?>[];
    for (final AppliedOperation op in result.operations) {
      _markWritten(op.key);
      mirroredKeys?.add(op.key);
      final Uint8List? newBytes = op.newValue;
      if (newBytes == null) {
        if (mirroredKeys != null) mirrored.add(null);
        _cache.remove(op.key);
        _memory?.remove(op.key);
        if (_hub.isWatched(op.key)) {
          events.add(
            DatabaseChangeEvent(
              type: ChangeType.delete,
              key: op.key,
              value: null,
              timestamp: now,
            ),
          );
        }
        continue;
      }
      final Uint8List envelope = _toEnvelope(newBytes, encodeKey(op.key));
      if (mirroredKeys != null) mirrored.add(envelope);
      final StoredRecord record = RecordEnvelope.decode(envelope);
      final MemoryStore? memory = _memory;
      if (memory != null) {
        // The envelope, not the decoded value, which also goes to
        // change-event listeners.
        memory.putEncoded(op.key, envelope, record.expiresAt);
      } else {
        _cache.put(op.key, envelope, expiresAt: record.expiresAt);
      }
      if (!_hub.isWatched(op.key)) continue;
      events.add(
        DatabaseChangeEvent(
          type: ChangeType.put,
          key: op.key,
          value: record.value,
          timestamp: now,
        ),
      );
    }
    if (mirroredKeys != null) _onApplied!(mirroredKeys, mirrored);
    for (final DatabaseChangeEvent event in events) {
      _hub.publish(event);
    }
  }

  /// Atomically sets [key] to [newValue] only if it currently holds
  /// [expectedValue], returning whether the swap happened.
  ///
  /// The comparison and the write run inside one serializable transaction,
  /// so no concurrent writer can slip between them.
  Future<bool> compareAndSwap<T>(
    String key,
    T? expectedValue,
    T newValue, {
    Duration? ttl,
    DateTime? expiresAt,
  }) {
    _ensureOpen();
    return transaction<bool>((ReaxTransaction tx) async {
      // Untyped: T is inferred from the arguments, so a literal such as
      // {'v': 1} makes it Map<String, int>, which no stored map is.
      final Object? current = await tx.get<Object?>(key);
      // Structural comparison: maps and lists read back from storage are
      // new objects, so identity (`!=`) would never match them.
      if (!valuesEqual(current, expectedValue)) return false;
      await tx.put(key, newValue, ttl: ttl, expiresAt: expiresAt);
      return true;
    }, isolationLevel: IsolationLevel.serializable);
  }

  // -- collections, queries and indexes -----------------------------------

  /// Returns a typed view of [name] that stores instances of [T].
  ///
  /// No code generation is involved: [fromJson] and [toJson] are ordinary
  /// functions. Documents are stored under `name:id`, so they participate in
  /// queries and secondary indexes like untyped documents.
  ReaxCollection<T> collection<T>(
    String name, {
    required T Function(Map<String, dynamic> json) fromJson,
    required Map<String, dynamic> Function(T value) toJson,
  }) {
    _ensureOpen();
    validateCollectionName(name);
    return ReaxCollection<T>(
      name: name,
      db: this,
      fromJson: fromJson,
      toJson: toJson,
    );
  }

  /// Returns a query builder over the documents of [collection].
  ///
  /// Throws [QueryException] when [collection] is empty or contains `:`.
  QueryBuilder query(String collection) {
    _ensureOpen();
    validateCollectionName(collection);
    return QueryBuilder(
      collection: collection,
      store: _documentStore,
      indexManager: _indexes,
      observe: _observe,
    );
  }

  /// Shorthand for an equality query over [collection].
  Future<List<Map<String, dynamic>>> where(
    String collection,
    String field,
    Object? value,
  ) => query(collection).whereEquals(field, value).find();

  /// Creates a secondary index over [fields] of [collection] and backfills
  /// it from existing documents. A single-element list creates a plain
  /// index; two or more fields create a compound index in that significance
  /// order.
  ///
  /// With [unique], two documents cannot have the same values in [fields]: a
  /// write that would do it throws [UniqueConstraintException] and stores
  /// nothing, and so does creating the index when two documents already have
  /// them. Values are equal as in a query (`5` and `5.0` are), a document
  /// where one of [fields] is null or missing is never refused, and one that
  /// has expired no longer counts.
  ///
  /// An index stays in the database, so it is created only once: creating it
  /// again throws a [QueryException]. To make one unique that is not, remove
  /// it first with [dropIndex].
  ///
  /// ```dart
  /// if (!db.hasIndex('users', 'email')) {
  ///   await db.createIndex('users', ['email'], unique: true);
  /// }
  /// ```
  Future<void> createIndex(
    String collection,
    List<String> fields, {
    bool unique = false,
  }) {
    _ensureOpen();
    return _track(
      () => _indexes.createCompoundIndex(collection, fields, unique: unique),
    );
  }

  /// [createIndex] for an index that a backup says was there. Values that
  /// repeat, which a version without unique indexes can have written, do not
  /// stop a restore.
  Future<void> _recreateIndex(
    String collection,
    List<String> fields, {
    required bool unique,
  }) => _track(
    () => _indexes.createCompoundIndex(
      collection,
      fields,
      unique: unique,
      verify: false,
    ),
  );

  /// Drops the index over [fields] of [collection].
  Future<void> dropIndex(String collection, List<String> fields) {
    _ensureOpen();
    return _track(() => _indexes.dropIndex(collection, fields));
  }

  /// Whether an index exists whose leading field is [field].
  bool hasIndex(String collection, String field) {
    _ensureOpen();
    return _indexes.hasIndex(collection, field);
  }

  /// All index definitions, optionally restricted to [collection].
  List<IndexDefinition> listIndexes([String? collection]) {
    _ensureOpen();
    return _indexes.listIndexes(collection);
  }

  // -- change streams -----------------------------------------------------

  /// Streams change events whose key matches [pattern].
  ///
  /// `*` matches everything, `prefix*` matches by prefix, and any other
  /// pattern without `*` matches that exact key.
  Stream<DatabaseChangeEvent> watch(String pattern) =>
      _watch(pattern, WatchKind.pattern);

  /// Streams change events for exactly [key], even when it contains a `*`.
  Stream<DatabaseChangeEvent> watchKey(String key) =>
      _watch(key, WatchKind.key);

  /// Streams change events for keys starting with [prefix], taken literally
  /// even when it contains a `*`.
  Stream<DatabaseChangeEvent> watchPrefix(String prefix) =>
      _watch(prefix, WatchKind.prefix);

  Stream<DatabaseChangeEvent> _watch(String text, WatchKind kind) {
    _ensureOpen();
    return _hub.watch(text, kind: kind);
  }

  /// Hands [observer] the events of this database, for live queries.
  void Function() _observe(HubObserver observer) => _hub.observe(observer);

  /// Streams change events for the documents of [collection].
  Stream<DatabaseChangeEvent> watchCollection(String collection) =>
      watchPrefix('$collection:');

  /// A [ReactiveStream] over every change in the database.
  ReactiveStream get changes => ReactiveStream(watch('*'));

  // -- maintenance --------------------------------------------------------

  /// Persists the in-memory write buffer to disk and checkpoints the WAL.
  Future<void> flush() {
    _ensureOpen();
    return _track(() => _guardIo(_path, () => _ioMutex.run(_storage.flush)));
  }

  /// Compacts the on-disk tables, reclaiming space from overwritten and
  /// deleted keys.
  Future<void> compact() {
    _ensureOpen();
    return _track(() => _guardIo(_path, () => _ioMutex.run(_storage.compact)));
  }

  /// Returns a description of this database.
  ///
  /// [DatabaseInfo.entryCount] is computed by iterating live user entries, so
  /// this is O(entries); the other fields are counters.
  Future<DatabaseInfo> info() async {
    _ensureOpen();
    int count = 0;
    await for (final String _ in keys()) {
      count++;
    }
    return DatabaseInfo(
      path: _path,
      schemaVersion: _header.schemaVersion,
      syncMode: _syncMode.name,
      encryptionType: _encryption.type.name,
      entryCount: count,
      sizeBytes: _storage.stats.sstableSizeBytes,
      indexCount: _indexes.listIndexes().length,
    );
  }

  /// Aggregated live statistics for cache, storage and transactions.
  Map<String, dynamic> statistics() {
    _ensureOpen();
    return _statisticsOf(
      _encryption.type,
      _cache.stats,
      _storage.stats,
      _transactions.stats,
    );
  }

  Map<String, dynamic> _statisticsOf(
    EncryptionType encryption,
    CacheStatistics cache,
    StorageStats storage,
    TransactionStats transactions,
  ) {
    return <String, dynamic>{
      'database': <String, dynamic>{
        'path': _path,
        'schemaVersion': _header.schemaVersion,
        'syncMode': _syncMode.name,
        'encryption': encryption.name,
      },
      'cache': <String, dynamic>{
        'entries': cache.entryCount,
        'memoryBytes': cache.memoryBytes,
        'hits': cache.hits,
        'misses': cache.misses,
        'evictions': cache.evictions,
        'expirations': cache.expirations,
        'hitRatio': cache.hitRatio,
      },
      'storage': <String, dynamic>{
        'memtableEntries': storage.memtableEntries,
        'memtableSizeBytes': storage.memtableSizeBytes,
        'sstableCount': storage.sstableCount,
        'sstableSizeBytes': storage.sstableSizeBytes,
        'levelTableCounts': storage.levelTableCounts,
        'lastSequenceNumber': storage.lastSequenceNumber,
      },
      'transactions': <String, dynamic>{
        'active': transactions.activeTransactions,
        'committed': transactions.committedTransactions,
        'aborted': transactions.abortedTransactions,
      },
    };
  }

  // -- 1.x diagnostics shims ----------------------------------------------

  /// The ReaxDB 1.x name for [info].
  ///
  /// Returns the real 2.0 [DatabaseInfo]. The 1.x version of this method
  /// reported a hardcoded path and `DateTime.now()` for both `createdAt` and
  /// `lastAccessed`; those fields no longer exist rather than being invented.
  @Deprecated('Use info(). Removed in 3.0.')
  Future<DatabaseInfo> getDatabaseInfo() => info();

  /// The ReaxDB 1.x name for [statistics].
  @Deprecated('Use statistics(). Removed in 3.0.')
  Future<Map<String, dynamic>> getStatistics() async => statistics();

  /// The ReaxDB 1.x name for [encryptionInfo].
  @Deprecated('Use encryptionInfo. Removed in 3.0.')
  Map<String, dynamic> getEncryptionInfo() => encryptionInfo;

  /// Performance counters, in the shape 1.x used.
  ///
  /// Every number here is measured. The 1.x version returned an
  /// `optimization` block of hardcoded `true` values describing nothing, and
  /// hit ratios that were NaN before the first read; that block is gone and
  /// the ratios come from the live cache statistics.
  @Deprecated(
    'Use statistics(), cacheStats, storageStats or transactionStats. '
    'Removed in 3.0.',
  )
  Map<String, dynamic> getPerformanceStats() {
    _ensureOpen();
    return _performanceStatsOf(
      _cache.stats,
      _storage.stats,
      _transactions.stats,
    );
  }

  static Map<String, dynamic> _performanceStatsOf(
    CacheStatistics cache,
    StorageStats storage,
    TransactionStats transactions,
  ) {
    return <String, dynamic>{
      'cache': <String, dynamic>{
        'hits': cache.hits,
        'misses': cache.misses,
        'hitRatio': cache.hitRatio,
        'entries': cache.entryCount,
        'evictions': cache.evictions,
      },
      'storage': <String, dynamic>{
        'sstableCount': storage.sstableCount,
        'sstableSizeBytes': storage.sstableSizeBytes,
        'memtableEntries': storage.memtableEntries,
        'lastSequenceNumber': storage.lastSequenceNumber,
      },
      'transactions': <String, dynamic>{
        'committed': transactions.committedTransactions,
        'aborted': transactions.abortedTransactions,
        'active': transactions.activeTransactions,
      },
    };
  }

  /// The ReaxDB 1.x stream of every change event.
  @Deprecated("Use watch('*') or changes. Removed in 3.0.")
  Stream<DatabaseChangeEvent> get changeStream => watch('*');

  /// The ReaxDB 1.x name for [watch].
  @Deprecated('Use watch(pattern). Removed in 3.0.')
  Stream<DatabaseChangeEvent> stream(String keyPattern) => watch(keyPattern);

  /// The ReaxDB 1.x name for [watch], as a [ReactiveStream].
  @Deprecated('Use watch(pattern). Removed in 3.0.')
  ReactiveStream watchPattern(String pattern) => ReactiveStream(watch(pattern));

  // -- backup and restore -------------------------------------------------

  /// Magic header of a ReaxDB export archive: "RXDB".
  static const int archiveMagic = 0x52584442;

  /// Format version of the export archive written by [exportTo].
  /// [importFrom] also restores version 1 archives written by 2.0.
  static const int archiveVersion = 2;

  /// Writes a consistent snapshot of this database to [archivePath].
  ///
  /// The archive holds every live entry (values decrypted from this
  /// database's own encryption) and the index definitions, so it can be
  /// restored into a database with different (or no) encryption. It is
  /// written to a temporary file and renamed into place, so a crash never
  /// destroys an earlier backup at the same path, and it ends with a SHA-256
  /// digest verified on import. Memory use does not grow with the database:
  /// records are streamed.
  ///
  /// **An archive is plaintext unless [encryption] is given.** Pass
  /// `EncryptionConfig.aes256(...)` or
  /// `EncryptionConfig.aes256FromPassphrase(...)` to encrypt every record
  /// (keys included) with AES-256-GCM; [importFrom] then needs the same
  /// configuration as `archiveEncryption`. Only the owner of the file can
  /// read it (mode 0600; Windows applies the folder's permissions).
  ///
  /// Writes are blocked for the duration of the snapshot scan, so the
  /// archive is a point-in-time image rather than a fuzzy copy. Returns the
  /// number of entries written.
  Future<int> exportTo(
    String archivePath, {
    EncryptionConfig encryption = const EncryptionConfig.none(),
  }) {
    _ensureOpen();
    return _track(
      () => _guardIo(
        archivePath,
        () => _ioMutex.run(
          () => _exportArchive(
            this,
            databaseHost.archiveAt(archivePath),
            encryption,
          ),
        ),
      ),
    );
  }

  /// Like [exportTo], but returns the archive instead of writing a file.
  ///
  /// This is the way to back up a database in a browser, where the app can
  /// upload the bytes or offer them as a download. It works on every
  /// platform and the format is the same, so an archive made on a phone can
  /// be restored in a browser and the other way round. The whole archive is
  /// held in memory: for a large database on a device with files, use
  /// [exportTo].
  Future<Uint8List> exportToBytes({
    EncryptionConfig encryption = const EncryptionConfig.none(),
  }) {
    _ensureOpen();
    return _track(
      () => _guardIo(
        _path,
        () => _ioMutex.run(() async {
          final MemoryArchive archive = MemoryArchive();
          await _exportArchive(this, archive, encryption);
          return archive.bytes!;
        }),
      ),
    );
  }

  /// Re-encrypts every value with [newEncryption] and returns the database
  /// opened with it. This instance is closed.
  ///
  /// Use it to rotate a key, to start encrypting a database, or to remove
  /// encryption (`EncryptionConfig.none()`). Every value is written again,
  /// so values written by 2.0.0 are also bound to their key afterwards.
  ///
  /// The data is exported to an archive next to the database, encrypted
  /// with a random key that exists only in memory, and restored into a
  /// temporary directory that replaces the database only when complete. No
  /// plaintext is written to disk, and a crash at any point leaves the
  /// database readable with either the old configuration or the new one,
  /// never a mix. It needs free space for about two copies of the data.
  ///
  /// New calls on this instance fail with [DatabaseClosedException] once
  /// this starts; calls already running finish first. On failure the
  /// database keeps its old encryption and this instance stays closed: open
  /// it again.
  Future<ReaxDB> rekey(EncryptionConfig newEncryption) async {
    _ensureOpen();
    _closing = true;
    // The database opened at the end logs to the same outputs, so closing
    // this one must leave them open unless that open never happens.
    final List<LogOutput> outputs = _logger.outputs;
    _keepLogOutputs = true;
    try {
      return await _rekey(newEncryption);
    } catch (_) {
      for (final LogOutput output in outputs) {
        try {
          await output.close();
        } catch (_) {
          // The rekey error is the one to report.
        }
      }
      rethrow;
    }
  }

  Future<ReaxDB> _rekey(EncryptionConfig newEncryption) async {
    final Random random = Random.secure();
    final EncryptionConfig transport = EncryptionConfig.aes256(
      key: Uint8List.fromList(
        List<int>.generate(32, (int _) => random.nextInt(256)),
      ),
    );
    final List<LogOutput> outputs = _logger.outputs;
    final Archive archive = databaseHost.temporaryArchive(_path);
    try {
      while (_inFlight.isNotEmpty) {
        await Future.wait<void>(_inFlight.toList());
      }
      await _guardIo(
        archive.path,
        () => _ioMutex.run(() => _exportArchive(this, archive, transport)),
      );
      await close();
      final void Function() reopenLogs = await databaseHost.releaseLogFiles(
        _path,
        outputs,
      );
      try {
        final ReaxDB restored = await _guardIo(
          _path,
          () => _importArchive(
            archive: archive,
            path: _path,
            encryption: newEncryption,
            archiveEncryption: transport,
            syncMode: _syncMode,
            overwrite: true,
          ),
        );
        await restored.close();
      } finally {
        reopenLogs();
      }
    } catch (_) {
      await close();
      rethrow;
    } finally {
      await archive.delete();
    }
    return _reopen(newEncryption, outputs);
  }

  /// Changes the passphrase of a database encrypted with
  /// [EncryptionConfig.aes256FromPassphrase], or encrypts a database that
  /// was not, and returns it opened with the new passphrase. See [rekey].
  Future<ReaxDB> changePassphrase(
    String newPassphrase, {
    int iterations = KeyDerivation.defaultIterations,
  }) => rekey(
    EncryptionConfig.aes256FromPassphrase(
      passphrase: newPassphrase,
      iterations: iterations,
    ),
  );

  /// Restores the archive at [archivePath] into a database at [path].
  ///
  /// The archive's checksum is verified over the whole file before anything
  /// is written; a mismatch throws [CorruptionException]. The data is
  /// restored into a temporary sibling directory, in batches, and moved to
  /// [path] only once complete, so a failure never leaves a half-restored
  /// database behind.
  ///
  /// [path] must be empty or non-existent unless [overwrite] is set. Even
  /// then, only a ReaxDB database is replaced (a directory without a ReaxDB
  /// header is refused), and only while no instance has it open.
  ///
  /// [encryption] configures the restored database. [archiveEncryption] is
  /// the configuration the archive was exported with, required for an
  /// encrypted archive; with it, an archive that is not encrypted is refused.
  /// Files that are not ReaxDB's in a replaced directory are kept. Index
  /// definitions recorded in the archive are
  /// recreated and backfilled. Returns the restored database, open.
  static Future<ReaxDB> importFrom({
    required String archivePath,
    required String path,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    EncryptionConfig? archiveEncryption,
    SyncMode syncMode = SyncMode.full,
    bool overwrite = false,
  }) => _guardIo(
    path,
    () => _importArchive(
      archive: databaseHost.archiveAt(archivePath),
      path: path,
      encryption: encryption,
      archiveEncryption: archiveEncryption,
      syncMode: syncMode,
      overwrite: overwrite,
    ),
  );

  /// Like [importFrom], but restores an archive held in memory, such as one
  /// from [exportToBytes].
  static Future<ReaxDB> importFromBytes(
    Uint8List archive, {
    required String path,
    EncryptionConfig encryption = const EncryptionConfig.none(),
    EncryptionConfig? archiveEncryption,
    SyncMode syncMode = SyncMode.full,
    bool overwrite = false,
  }) => _guardIo(
    path,
    () => _importArchive(
      archive: MemoryArchive(archive),
      path: path,
      encryption: encryption,
      archiveEncryption: archiveEncryption,
      syncMode: syncMode,
      overwrite: overwrite,
    ),
  );

  /// Whether there is a database at [path], open or not.
  ///
  /// One written by ReaxDB 1.x does not count: see [inspect1x].
  static Future<bool> databaseExists(String path) =>
      _guardIo(path, () => databaseHost.databaseExists(path));

  /// Deletes the database at [path] with everything in it, for good.
  ///
  /// Returns false when there is no database there. Throws
  /// [DatabaseLockedException] when it is open: close it first. Files in the
  /// directory that are not ReaxDB's are kept.
  static Future<bool> deleteDatabase(String path) => _guardIo(path, () async {
    final String canonical = _canonicalize(path);
    if (_instances.containsKey(canonical)) {
      throw DatabaseLockedException(
        'Database at "$canonical" is open. Close it before deleting it.',
        path: canonical,
      );
    }
    return databaseHost.deleteDatabase(path);
  });

  // -- lifecycle ----------------------------------------------------------

  /// Closes the database.
  ///
  /// Drains work already accepted, flushes and closes the storage engine and
  /// its WAL, closes the transaction manager, index manager, cache, change
  /// stream hub and logger, releases the on-disk lock, and unregisters the
  /// instance so the path can be opened again. Idempotent.
  ///
  /// A failure in one step never strands the database: the remaining steps
  /// still run, the lock is released and the path can be opened again; the
  /// first error is rethrown afterwards. A second call made while closing
  /// waits for the first one.
  Future<void> close() {
    if (_closed) return Future<void>.value();
    return _closeFuture ??= _closeOnce();
  }

  Future<void> _closeOnce() async {
    _closing = true;
    Object? firstError;
    StackTrace? firstStack;
    Future<void> step(Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stack) {
        firstError ??= error;
        firstStack ??= stack;
      }
    }

    try {
      await step(() async {
        while (_inFlight.isNotEmpty) {
          await Future.wait<void>(_inFlight.toList());
        }
      });
      await _ioMutex.run(() async {
        await step(_transactions.close);
        await step(_indexes.close);
        await step(_storage.close);
        _cache.clear();
        _memory?.clear();
        await step(_hub.close);
      });
    } finally {
      _instances.remove(_path);
      await step(_site.release);
      // Not awaited: [ReaxLogger.close] waits for it, but not forever.
      unawaited(_logger.info('Database closed'));
      if (_keepLogOutputs) _logger.clearOutputs();
      await step(_logger.close);
      _closed = true;
      _closing = false;
    }
    final Object? error = firstError;
    if (error != null) Error.throwWithStackTrace(error, firstStack!);
  }

  /// Closes every database open in this isolate. Intended for tests.
  static Future<void> closeAll() async {
    for (final ReaxDB db in _instances.values.toList()) {
      await db.close();
    }
  }

  static String _canonicalize(String path) => databaseHost.canonicalize(path);
}

/// A transaction handle with typed values.
///
/// Reads observe the transaction's own pending writes; writes are buffered
/// and applied atomically at commit.
final class ReaxTransaction {
  ReaxTransaction._(this._db, Transaction tx)
    : _tx = tx,
      id = tx.id,
      isolationLevel = tx.isolationLevel,
      _remote = null;

  /// A transaction whose engine runs in a background isolate: every call is
  /// forwarded to the transaction [handle] there.
  ReaxTransaction._remote(
    this._db,
    _EngineClient client,
    int handle,
    this.id,
    this.isolationLevel,
  ) : _remote = (client, handle);

  final ReaxDB _db;
  late final Transaction _tx;
  final (_EngineClient, int)? _remote;

  /// Identifier of the underlying transaction.
  final int id;

  /// Isolation level this transaction runs under.
  final IsolationLevel isolationLevel;

  /// Reads [key] within the transaction, or null when absent or expired.
  Future<T?> get<T>(String key) async {
    final (_EngineClient, int)? remote = _remote;
    if (remote != null) {
      return ReaxDB._cast<T>(
        key,
        await remote.$1.call(_opTxGet, remote.$2, key),
      );
    }
    final Uint8List? stored = await _tx.get(key);
    if (stored == null) return null;
    final StoredRecord record = RecordEnvelope.decode(
      _db._toEnvelope(stored, ReaxDB.encodeKey(key)),
    );
    if (record.isExpiredAt(DateTime.now())) return null;
    return ReaxDB._cast<T>(key, record.value);
  }

  /// Buffers a write of [key] = [value] to apply at commit.
  Future<void> put(
    String key,
    Object? value, {
    Duration? ttl,
    DateTime? expiresAt,
  }) {
    // Checked before returning, so that a put nobody awaits still makes the
    // transaction fail instead of committing without it.
    ReaxDB._checkWritable(key);
    final (_EngineClient, int)? remote = _remote;
    if (remote != null) {
      ReaxDB._checkKey(key);
      return remote.$1.call(
        _opTxPut,
        remote.$2,
        key,
        value,
        ReaxDB._resolveExpiry(ttl, expiresAt),
      );
    }
    final Uint8List keyBytes = ReaxDB.encodeKey(key);
    return _tx.put(
      key,
      _db._toStored(
        RecordEnvelope.encode(
          value,
          expiresAt: ReaxDB._resolveExpiry(ttl, expiresAt),
        ),
        keyBytes,
      ),
    );
  }

  /// Buffers a deletion of [key] to apply at commit.
  Future<void> delete(String key) {
    ReaxDB.encodeKey(key);
    final (_EngineClient, int)? remote = _remote;
    if (remote != null) return remote.$1.call(_opTxDelete, remote.$2, key);
    return _tx.delete(key);
  }
}

/// The entries of a database in memory, for as long as it is open.
final class _EntriesNow<T> extends Iterable<ReaxEntry<T>> {
  const _EntriesNow(this._db, this._entries, this._limit);

  final ReaxDB _db;
  final Iterable<MemoryEntry> _entries;
  final int? _limit;

  @override
  Iterator<ReaxEntry<T>> get iterator {
    _db._ensureOpen();
    return _EntriesNowIterator<T>(_db, _entries.iterator, _limit);
  }
}

/// One iterator for all it takes to go through entries, instead of one
/// around the other for each: this is the fastest way to read them all.
final class _EntriesNowIterator<T> implements Iterator<ReaxEntry<T>> {
  _EntriesNowIterator(this._db, this._entries, this._limit);

  final ReaxDB _db;
  final Iterator<MemoryEntry> _entries;
  final int? _limit;
  int _count = 0;

  /// Whether a map read from memory is a [T] as it is.
  final bool _anyMap = <CopyOnWriteMap>[] is List<T>;

  ReaxEntry<T>? _current;

  @override
  ReaxEntry<T> get current => _current!;

  @override
  bool moveNext() {
    _db._ensureOpen();
    final int? limit = _limit;
    if ((limit != null && _count >= limit) || !_entries.moveNext()) {
      _current = null;
      return false;
    }
    _count++;
    final MemoryEntry entry = _entries.current;
    if (_anyMap) {
      final Object? value = entry.value;
      if (value is Map<String, dynamic>) {
        _current = ReaxEntry<T>(
          key: entry.key,
          value: CopyOnWriteMap(value) as T,
          expiresAt: entry.expiresAt,
        );
        return true;
      }
    }
    _current = ReaxDB._entryOf<T>(entry);
    return true;
  }
}

/// One buffered mutation flowing through the write pipeline.
final class _Mutation {
  _Mutation.put(this.key, Object? value, this.expiresAt)
    : envelope = RecordEnvelope.encode(value, expiresAt: expiresAt),
      isDelete = false,
      onlyIfExpired = false {
    ReaxDB._checkWritable(key);
  }

  _Mutation.delete(this.key)
    : envelope = null,
      expiresAt = null,
      isDelete = true,
      onlyIfExpired = false;

  /// A delete that is skipped unless the stored entry is expired when the
  /// pipeline applies it (TTL reclamation).
  _Mutation.deleteIfExpired(this.key)
    : envelope = null,
      expiresAt = null,
      isDelete = true,
      onlyIfExpired = true;

  final String key;
  final Uint8List? envelope;
  final DateTime? expiresAt;
  final bool isDelete;
  final bool onlyIfExpired;

  /// The value as a later read returns it, or null for a delete.
  ///
  /// Decoded from [envelope] and never the object the caller passed: that
  /// one can differ from what is stored (a `Map<dynamic, dynamic>`, nested
  /// objects with a `toJson`) and can change after the call. Indexing or
  /// publishing it would describe a document that is not in the database.
  late final Object? storedValue = isDelete
      ? null
      : RecordEnvelope.decode(envelope!).value;

  /// [storedValue] when it is a document, else null.
  Map<String, dynamic>? get storedDocument {
    final Object? value = storedValue;
    return value is Map<String, dynamic> ? value : null;
  }
}

/// Runs transaction commits inside the facade's write pipeline.
final class _FacadeCommitPipeline implements CommitPipeline {
  ReaxDB? _db;

  void attach(ReaxDB db) => _db = db;

  ReaxDB get _attached {
    final ReaxDB? db = _db;
    if (db == null) {
      throw const DatabaseClosedException('Database is not open yet');
    }
    return db;
  }

  @override
  Future<T> exclusive<T>(Future<T> Function() action) =>
      _attached._ioMutex.run(action);

  @override
  Future<List<WriteOp>> extraOps(List<AppliedOperation> applied) =>
      _attached._transactionIndexOps(applied);

  @override
  void afterCommit(CommitResult result) =>
      _attached._afterTransactionCommit(result);

  @override
  void onAfterCommitError(Object error, StackTrace stack) {
    unawaited(
      _attached._logger.error(
        'Post-commit maintenance failed after a durable commit: $error',
      ),
    );
  }
}

/// The `collection:id` decomposition of a document key.
final class _DocumentAddress {
  const _DocumentAddress(this.collection, this.id);

  final String collection;
  final String id;

  static _DocumentAddress? parse(String key) {
    final int separator = key.indexOf(':');
    if (separator <= 0) return null;
    return _DocumentAddress(
      key.substring(0, separator),
      key.substring(separator + 1),
    );
  }
}

/// [DocumentStore] implemented over the facade, so query-driven updates and
/// deletes go through the same write pipeline as any other mutation.
final class _FacadeDocumentStore implements DocumentStore {
  const _FacadeDocumentStore(this._db);

  final ReaxDB _db;

  /// In memory mode documents come straight from the memory store, without
  /// a copy per document: the query layer copies only what it returns.
  @override
  bool get sharesDocuments => _db._memory != null;

  @override
  bool visitDocumentsNow(
    String collection,
    bool Function(Map<String, dynamic> document) test,
    bool Function(DocumentRecord record) visit,
  ) {
    final MemoryStore? memory = _db._memory;
    if (memory == null) return false;
    _db._ensureOpen();
    final String prefix = '$collection:';
    memory.walk(prefix, MemoryStore.prefixUpperBound(prefix), DateTime.now(), (
      MemoryEntry entry,
    ) {
      final Object? value = entry.value;
      return value is! Map<String, dynamic> ||
          !test(value) ||
          visit(
            DocumentRecord.fromKey(
              entry.key,
              prefix.length,
              value,
              expiresAt: entry.expiresAt,
            ),
          );
    });
    return true;
  }

  @override
  bool walkDocumentsNow(
    String collection,
    bool Function(Map<String, dynamic> document) visit,
  ) {
    final MemoryStore? memory = _db._memory;
    if (memory == null) return false;
    _db._ensureOpen();
    final String prefix = '$collection:';
    memory.walk(prefix, MemoryStore.prefixUpperBound(prefix), DateTime.now(), (
      MemoryEntry entry,
    ) {
      final Object? value = entry.value;
      return value is! Map<String, dynamic> || visit(value);
    });
    return true;
  }

  @override
  int? sizeNow(String collection) {
    final String prefix = '$collection:';
    return _db._memory?.countBetween(
      prefix,
      MemoryStore.prefixUpperBound(prefix),
    );
  }

  @override
  List<DocumentRecord>? getDocumentsNow(String collection, List<String> ids) {
    final MemoryStore? memory = _db._memory;
    if (memory == null) return null;
    _db._ensureOpen();
    final DateTime now = DateTime.now();
    final List<DocumentRecord> out = <DocumentRecord>[];
    for (final String id in ids) {
      final MemoryEntry? entry = memory['$collection:$id'];
      if (entry == null || entry.isExpiredAt(now)) continue;
      final Object? value = entry.value;
      if (value is Map<String, dynamic>) {
        out.add(DocumentRecord(id, value, expiresAt: entry.expiresAt));
      }
    }
    return out;
  }

  @override
  Stream<List<DocumentRecord>> scanDocuments(String collection) async* {
    final List<DocumentRecord> now = <DocumentRecord>[];
    if (visitDocumentsNow(collection, (_) => true, (DocumentRecord record) {
      now.add(record);
      return true;
    })) {
      yield now;
      return;
    }
    final DateTime start = DateTime.now();
    await for (final (List<KeyValue> pairs, int prefixLength) in _stored(
      collection,
    )) {
      final List<DocumentRecord> records = <DocumentRecord>[];
      for (final KeyValue pair in pairs) {
        final StoredRecord record = RecordEnvelope.decode(
          _db._toEnvelope(pair.value, pair.key),
        );
        final Object? value = record.value;
        if (value is! Map<String, dynamic> || record.isExpiredAt(start)) {
          continue;
        }
        records.add(
          DocumentRecord.fromKeyBytes(
            pair.key,
            prefixLength,
            value,
            expiresAt: record.expiresAt,
          ),
        );
      }
      if (records.isNotEmpty) yield records;
    }
  }

  @override
  Future<int> countDocuments(String collection) async {
    int count = 0;
    final DateTime now = DateTime.now();
    final MemoryStore? memory = _db._memory;
    if (memory != null) {
      _db._ensureOpen();
      final String prefix = '$collection:';
      memory.walk(prefix, MemoryStore.prefixUpperBound(prefix), now, (_) {
        count++;
        return true;
      });
      return count;
    }
    // Values are decrypted just far enough to check their expiry, and
    // documents are never decoded.
    await for (final (List<KeyValue> pairs, int _) in _stored(collection)) {
      for (final KeyValue pair in pairs) {
        if (!RecordEnvelope.isExpired(
          _db._toEnvelope(pair.value, pair.key),
          now,
        )) {
          count++;
        }
      }
    }
    return count;
  }

  /// The stored entries of [collection], with the length of the part of
  /// their keys that comes before the id.
  Stream<(List<KeyValue>, int)> _stored(String collection) {
    _db._ensureOpen();
    final Uint8List prefix = ReaxDB.encodeKey('$collection:');
    return ReaxDB._guardIoStream(
      _db._path,
      _db._storage.scanChunks(
        startKey: prefix,
        endKey: IndexKeyCodec.prefixUpperBound(prefix),
      ),
    ).map((List<KeyValue> pairs) => (pairs, prefix.length));
  }

  @override
  Future<Map<String, dynamic>?> getDocument(String collection, String id) =>
      _db.get<Map<String, dynamic>>('$collection:$id');

  @override
  Future<List<DocumentRecord>> getDocuments(
    String collection,
    List<String> ids,
  ) async {
    final List<DocumentRecord>? now = getDocumentsNow(collection, ids);
    if (now != null) return now;
    _db._ensureOpen();
    final List<DocumentRecord> found = <DocumentRecord>[];
    final List<StoredRecord?> records = await _db._getRecords(<String>[
      for (final String id in ids) '$collection:$id',
    ]);
    for (int i = 0; i < ids.length; i++) {
      final Object? value = records[i]?.value;
      if (value is Map<String, dynamic>) {
        found.add(
          DocumentRecord(ids[i], value, expiresAt: records[i]!.expiresAt),
        );
      }
    }
    return found;
  }

  @override
  Future<void> putDocument(
    String collection,
    String id,
    Map<String, dynamic> document,
  ) => _db.put('$collection:$id', document);

  @override
  Future<void> deleteDocument(String collection, String id) =>
      _db.delete('$collection:$id');

  @override
  Future<void> putDocuments(
    String collection,
    List<DocumentRecord> documents,
  ) => documents.isEmpty
      ? Future<void>.value()
      : _db._putRecords(collection, documents);

  @override
  Future<void> deleteDocuments(String collection, List<String> ids) =>
      ids.isEmpty
      ? Future<void>.value()
      : _db.deleteBatch(<String>[
          for (final String id in ids) '$collection:$id',
        ]);
}

/// The persisted database header.
///
/// Holds the schema version and, for passphrase-based encryption, the random
/// PBKDF2 salt and iteration count. Stored as CRC32-checked JSON in
/// `reaxdb.meta`, written atomically through a temporary file and rename.
final class _DatabaseHeader {
  const _DatabaseHeader({
    required this.schemaVersion,
    required this.encryptionType,
    required this.kdfSalt,
    required this.kdfIterations,
    required this.createdAtMs,
    this.keyCheck,
  });

  /// Header format version.
  ///
  /// Still 1: fields added since 2.0.0 ([keyCheck]) are optional, and 2.0.0
  /// ignores fields it does not know.
  static const int formatVersion = 1;

  final int schemaVersion;
  final String encryptionType;
  final Uint8List? kdfSalt;
  final int? kdfIterations;
  final int createdAtMs;

  /// Token from `EncryptionEngine.createKeyCheck`, proving which key the
  /// database was written with. Null for a 2.0.0 database until its first
  /// open with a verified key.
  final Uint8List? keyCheck;

  _DatabaseHeader withSchemaVersion(int version) => _DatabaseHeader(
    schemaVersion: version,
    encryptionType: encryptionType,
    kdfSalt: kdfSalt,
    kdfIterations: kdfIterations,
    createdAtMs: createdAtMs,
    keyCheck: keyCheck,
  );

  _DatabaseHeader withKeyCheck(Uint8List token) => _DatabaseHeader(
    schemaVersion: schemaVersion,
    encryptionType: encryptionType,
    kdfSalt: kdfSalt,
    kdfIterations: kdfIterations,
    createdAtMs: createdAtMs,
    keyCheck: token,
  );

  /// Loads the header of the database [directory], creating it on first
  /// open.
  ///
  /// Validates that [encryption] matches what the database was created with
  /// and reuses the persisted KDF salt so the same passphrase derives the
  /// same key on every open.
  static Future<_DatabaseHeader> load(
    String directory,
    DatabaseSite site,
    EncryptionConfig encryption,
    int requestedSchemaVersion,
  ) async {
    final Uint8List? raw = await site.readHeader();
    if (raw == null) {
      final _DatabaseHeader header = _DatabaseHeader(
        schemaVersion: requestedSchemaVersion,
        encryptionType: encryption.type.name,
        kdfSalt: encryption is Aes256PassphraseConfig
            ? KeyDerivation.generateSalt()
            : null,
        kdfIterations: encryption is Aes256PassphraseConfig
            ? encryption.iterations
            : null,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      );
      await header.save(site);
      return header;
    }

    final Map<String, dynamic> envelope;
    try {
      envelope = jsonDecode(utf8.decode(raw)) as Map<String, dynamic>;
    } catch (error) {
      throw CorruptionException(
        'Database header is not readable JSON',
        path: site.headerPath,
        cause: error,
      );
    }
    final String payload = envelope['payload'] as String? ?? '';
    final int checksum = envelope['crc32'] as int? ?? -1;
    if (Crc32.compute(Uint8List.fromList(utf8.encode(payload))) != checksum) {
      throw CorruptionException(
        'Database header checksum mismatch',
        path: site.headerPath,
      );
    }
    final Map<String, dynamic> data =
        jsonDecode(payload) as Map<String, dynamic>;
    final int headerVersion = data['formatVersion'] as int? ?? 0;
    if (headerVersion != formatVersion) {
      throw CorruptionException(
        'Unsupported database header version $headerVersion '
        '(supported: $formatVersion)',
        path: site.headerPath,
      );
    }

    final String storedType = data['encryptionType'] as String;
    if (storedType != encryption.type.name) {
      throw EncryptionException(
        'Database at "$directory" was created with encryption "$storedType" '
        'but was opened with "${encryption.type.name}". Reopen it with the '
        'original configuration, or export and import the data.',
      );
    }

    final String? saltBase64 = data['kdfSalt'] as String?;
    final int? iterations = data['kdfIterations'] as int?;
    if (encryption is Aes256PassphraseConfig) {
      if (saltBase64 == null) {
        throw const EncryptionException(
          'Database header has no KDF salt but a passphrase configuration was '
          'supplied. The database was created with a raw-key configuration.',
        );
      }
      if (iterations != encryption.iterations) {
        throw EncryptionException(
          'Database was created with $iterations PBKDF2 iterations but '
          '${encryption.iterations} were requested. Use the original '
          'iteration count, or export and import the data.',
        );
      }
    }

    final String? keyCheckBase64 = data['keyCheck'] as String?;
    return _DatabaseHeader(
      schemaVersion: data['schemaVersion'] as int,
      encryptionType: storedType,
      kdfSalt: saltBase64 == null ? null : base64Decode(saltBase64),
      kdfIterations: iterations,
      createdAtMs: data['createdAtMs'] as int? ?? 0,
      keyCheck: keyCheckBase64 == null ? null : base64Decode(keyCheckBase64),
    );
  }

  /// Writes this header into [site] atomically.
  Future<void> save(DatabaseSite site) {
    final String payload = jsonEncode(<String, dynamic>{
      'formatVersion': formatVersion,
      'schemaVersion': schemaVersion,
      'encryptionType': encryptionType,
      if (kdfSalt != null) 'kdfSalt': base64Encode(kdfSalt!),
      if (kdfIterations != null) 'kdfIterations': kdfIterations,
      'createdAtMs': createdAtMs,
      if (keyCheck != null) 'keyCheck': base64Encode(keyCheck!),
    });
    final String document = jsonEncode(<String, dynamic>{
      'payload': payload,
      'crc32': Crc32.compute(Uint8List.fromList(utf8.encode(payload))),
    });
    return site.writeHeader(utf8.encode(document));
  }
}

/// The ReaxDB 1.x database configuration object.
///
/// Kept so 1.x code compiles. [ReaxDB.open] maps it onto the 2.0 options:
///
/// | 1.x field | 2.0 equivalent |
/// |---|---|
/// | `memtableSizeMB` | `memtableSizeBytes` (times 1024 * 1024) |
/// | `syncWrites` | `syncMode: SyncMode.full` / `SyncMode.none` |
/// | `l1CacheSize` + `l2CacheSize` + `l3CacheSize` | `cacheMaxEntries` (their sum: 2.0 has one cache, not three) |
/// | `encryptionType` + `encryptionKey` | `encryption: EncryptionConfig...` |
///
/// The remaining fields are accepted and IGNORED, because they never
/// controlled anything in 1.x either: `pageSize`, `compressionEnabled`,
/// `maxImmutableMemtables`, `cacheSize` and `enableCache`.
@Deprecated(
  'Use the named parameters of ReaxDB.open (syncMode, memtableSizeBytes, '
  'cacheMaxEntries, cacheMaxMemoryBytes, encryption). Removed in 3.0.',
)
final class DatabaseConfig {
  /// Creates a 1.x-shaped configuration.
  const DatabaseConfig({
    required this.memtableSizeMB,
    required this.pageSize,
    required this.l1CacheSize,
    required this.l2CacheSize,
    required this.l3CacheSize,
    required this.compressionEnabled,
    required this.syncWrites,
    required this.maxImmutableMemtables,
    required this.cacheSize,
    required this.enableCache,
    this.encryptionType = EncryptionType.none,
  });

  /// The 1.x default configuration.
  factory DatabaseConfig.defaultConfig() => const DatabaseConfig(
    memtableSizeMB: 4,
    pageSize: 4096,
    l1CacheSize: 1000,
    l2CacheSize: 10000,
    l3CacheSize: 100,
    compressionEnabled: true,
    syncWrites: true,
    maxImmutableMemtables: 4,
    cacheSize: 50,
    enableCache: true,
  );

  /// The 1.x XOR configuration. XOR is obfuscation, not encryption.
  factory DatabaseConfig.withXorEncryption() => const DatabaseConfig(
    memtableSizeMB: 4,
    pageSize: 4096,
    l1CacheSize: 1000,
    l2CacheSize: 10000,
    l3CacheSize: 100,
    compressionEnabled: true,
    syncWrites: true,
    maxImmutableMemtables: 4,
    cacheSize: 50,
    enableCache: true,
    encryptionType: EncryptionType.obfuscation,
  );

  /// The 1.x AES-256 configuration.
  factory DatabaseConfig.withAes256Encryption() => const DatabaseConfig(
    memtableSizeMB: 4,
    pageSize: 4096,
    l1CacheSize: 1000,
    l2CacheSize: 10000,
    l3CacheSize: 100,
    compressionEnabled: true,
    syncWrites: true,
    maxImmutableMemtables: 4,
    cacheSize: 50,
    enableCache: true,
    encryptionType: EncryptionType.aes256,
  );

  /// Write buffer size in megabytes. Maps to `memtableSizeBytes`.
  final int memtableSizeMB;

  /// Ignored: 2.0 has no page-oriented store.
  final int pageSize;

  /// First cache tier size. Summed into `cacheMaxEntries`.
  final int l1CacheSize;

  /// Second cache tier size. Summed into `cacheMaxEntries`.
  final int l2CacheSize;

  /// Third cache tier size. Summed into `cacheMaxEntries`.
  final int l3CacheSize;

  /// Ignored: 1.x never compressed anything.
  final bool compressionEnabled;

  /// Whether writes are fsynced. Maps to `syncMode`.
  final bool syncWrites;

  /// Ignored: the 2.0 engine manages its own flush pipeline.
  final int maxImmutableMemtables;

  /// Ignored.
  final int cacheSize;

  /// Ignored: the cache is always on and bounded by `cacheMaxEntries`.
  final bool enableCache;

  /// Which cipher to apply. Combined with `encryptionKey` in `ReaxDB.open`.
  final EncryptionType encryptionType;
}

/// The subset of a deprecated [DatabaseConfig] that still means something.
final class _TuningOverrides {
  const _TuningOverrides({
    this.syncMode,
    this.memtableSizeBytes,
    this.cacheMaxEntries,
  });

  // ignore: deprecated_member_use_from_same_package
  factory _TuningOverrides.from(DatabaseConfig? config) {
    if (config == null) return const _TuningOverrides();
    return _TuningOverrides(
      syncMode: config.syncWrites ? SyncMode.full : SyncMode.none,
      memtableSizeBytes: config.memtableSizeMB * 1024 * 1024,
      cacheMaxEntries:
          config.l1CacheSize + config.l2CacheSize + config.l3CacheSize,
    );
  }

  final SyncMode? syncMode;
  final int? memtableSizeBytes;
  final int? cacheMaxEntries;
}

/// Serializes async critical sections in FIFO order.
final class _Mutex {
  Future<void> _tail = Future<void>.value();

  /// Runs [action] after everything already queued has finished.
  Future<T> run<T>(Future<T> Function() action) async {
    final Future<void> previous = _tail;
    final Completer<void> gate = Completer<void>();
    _tail = gate.future;
    await previous;
    try {
      return await action();
    } finally {
      gate.complete();
    }
  }
}
