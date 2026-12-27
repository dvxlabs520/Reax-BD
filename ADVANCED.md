# ReaxDB — advanced guide

Everything here describes behaviour that exists in the code. Where a guarantee
has limits, the limits are stated.

## Contents

- [Opening a database](#opening-a-database)
- [Keys and values](#keys-and-values)
- [Schema versions](#schema-versions)
- [Durability contract](#durability-contract)
- [Isolation levels](#isolation-levels)
- [The write pipeline](#the-write-pipeline)
- [Key space and the reserved 0x00 prefix](#key-space-and-the-reserved-0x00-prefix)
- [Storage engine](#storage-engine)
- [Cache](#cache)
- [Keeping every value in memory](#keeping-every-value-in-memory)
- [Running the engine in a background isolate](#running-the-engine-in-a-background-isolate)
- [On the web](#on-the-web)
- [Queries, indexes and the total order](#queries-indexes-and-the-total-order)
- [Encryption](#encryption)
- [TTL and expiry](#ttl-and-expiry)
- [Change streams](#change-streams)
- [Logging and redaction](#logging-and-redaction)
- [Concurrency model](#concurrency-model)
- [Operational notes](#operational-notes)
- [Errors](#errors)

## Opening a database

```dart
final db = await ReaxDB.open(
  path: '/absolute/path/to/app', // on iOS/Android, from path_provider

  // Durability.
  syncMode: SyncMode.full,

  // Encryption.
  encryption: EncryptionConfig.aes256(key: keyBytes32),

  // Storage tuning.
  memtableSizeBytes: 4 * 1024 * 1024,

  // Cache tuning.
  cacheMaxEntries: 10000,
  cacheMaxMemoryBytes: 64 * 1024 * 1024,
  cacheDefaultTtl: null,

  // Change streams: undelivered events one subscription may queue.
  changeStreamBufferSize: 10000,

  // Logging.
  logLevel: LogLevel.warning,
  logOutputs: [ConsoleLogOutput()],
  loggerName: 'app',

  // Transactions.
  defaultIsolationLevel: IsolationLevel.readCommitted,
  lockTimeout: const Duration(seconds: 10),

  // Schema.
  schemaVersion: 1,
  onUpgrade: null,
);
```

`close()` drains work already accepted, then closes the transaction manager,
the index manager, the storage engine (which flushes the memtable and closes
the WAL), the cache, the change-stream hub and the logger, releases the
on-disk lock and unregisters the instance. It is idempotent, a second call
made while closing waits for the first, and a failure in one step does not
skip the others: the lock is always released and the first error is rethrown
at the end.

`ReaxDB.closeAll()` closes every instance open in the current isolate. It
exists for tests and for shutdown hooks.

## Keys and values

Keys are strings, encoded as UTF-8. They must be non-empty and must not start
with byte `0x00`, which is reserved for ReaxDB's internal key space
(secondary index postings and index metadata). A reserved key throws
`InvalidKeyException`.

Values may be `String`, `int`, `double`, `bool`, `null`, bytes, or anything
`jsonEncode` accepts (maps and lists of the above). A `Uint8List`, or a
`List<int>` whose values all fit in a byte, is stored as bytes and reads back
as a `Uint8List`; any other list of ints is stored as a list of numbers.
Anything else throws `SerializationException` at write time. ReaxDB never
silently stores a mangled value or returns `null` to mean "decode failed".

Keys are stored as UTF-8, which cannot hold half of a surrogate pair (what is
left when a string is cut in the middle of an emoji). Writing such a key
throws `InvalidKeyException`. Values keep such strings exactly.

Documents use the key shape `collection:id`. That is what queries, indexes and
typed collections address. Typed collections store ordinary documents under
`<name>:<id>`, so they share indexes, queries and change streams with untyped
access.

## Schema versions

The version passed as `schemaVersion` lives in the database header. Opening
with a lower version than the stored one throws `SchemaVersionException`:
there are no downgrades. Opening with a higher version and no `onUpgrade`
callback also throws, rather than reading old data as if it were new.

## Durability contract

An awaited write that returns normally is recoverable, to the extent the
effective sync mode promises:

| `SyncMode` | Behaviour | Survives |
| --- | --- | --- |
| `none` | WAL records buffered in memory, written opportunistically | nothing guaranteed |
| `os` | WAL records handed to the OS with `write()` before the call returns | process kill |
| `full` (default) | WAL records fsynced with `RandomAccessFile.flush()` before the call returns | OS crash and power loss, within the limits below |

Limits of `full`:

- On macOS and iOS, `fsync` hands the data to the drive but does not force
  the drive to empty its own write cache (that takes `F_FULLFSYNC`, which
  ReaxDB does not issue, as SQLite does not by default). A power cut at the
  wrong moment can still lose the last writes the drive had cached.
- File creations, renames and deletions are made durable by fsyncing their
  directory, through `dart:ffi` on Linux, Android, macOS and iOS. Windows
  journals this metadata itself.

```dart
final db = await ReaxDB.open(path: '/data/app', syncMode: SyncMode.os);

// One individual write that must survive power loss:
await db.put('payment:1', receipt, sync: SyncMode.full);
```

A per-write `sync` override only ever strengthens durability; it cannot weaken
the database default. See [Choosing a sync mode](#choosing-a-sync-mode).

## Isolation levels

Four levels are implemented. Do not assume more than is listed.

### `IsolationLevel.readCommitted` (default)

Reads take no locks and always observe the latest committed value. Writes take
exclusive key locks held until commit or abort. Dirty reads are impossible
because uncommitted writes never reach storage. Non-repeatable reads are
possible.

**Lost updates are possible too.** Two transactions that each read a counter,
add one and write it back can both commit, and the counter goes up by one:
the read takes no lock, so neither sees the other. Measured: 20 concurrent
increments under `readCommitted` end at 1, under `serializable` at 20. Use
`serializable` (or `compareAndSwap`) for read-modify-write logic.
`compareAndSwap` runs its read and write inside one serializable transaction,
and compares maps and lists by content.

### `IsolationLevel.repeatableRead`

Reads take shared key locks held until commit or abort and are served from the
transaction's read set on repeat, so a value read twice never changes. Reading
an absent key also locks that key, which blocks a concurrent insert of that
exact key.

### `IsolationLevel.serializable`

`repeatableRead` plus commit-time revalidation of the whole read set, including
keys read as absent. "Read a missing key, someone else inserts it, commit" is
rejected with `TransactionConflictException`.

**Limit:** point reads and writes are serializable. Range and predicate
phantoms are out of scope, because the transaction API has no range read — a
query executed outside the transaction is not part of its read set.

### `IsolationLevel.optimistic`

No locks. Reads record the committed version of each key (taken before the
read, so a commit that lands during it is caught); commit revalidates the
version of every key read or written and fails with
`TransactionConflictException` if any changed. Plain `put`/`delete` calls
bump versions too, so an optimistic commit never overwrites a write made
outside any transaction. First committer wins.

`repeatableRead` and `serializable` currently run the same code: both hold
shared locks on reads and revalidate the read set at commit.

### Retries

`db.transaction(..., maxAttempts: 3)` retries only on
`TransactionConflictException` and `DeadlockException`, with exponential
backoff (`5ms * 2^(attempt-1)`, no jitter). Any other exception aborts and
propagates immediately.

Deadlocks are detected by cycle detection in the lock manager and reported as
`DeadlockException`. `lockTimeout` is a backstop for waits that are not part of
a detected cycle; exceeding it raises `TransactionTimeoutException`.

## The write pipeline

One private method, `ReaxDB._applyMutations`, mutates storage on behalf of a
plain user write; transactions commit through the same lock and the same
ordering (see below). It runs, in order:

1. **Build the batch.** For each mutation, if the key parses as
   `collection:id` and that collection has indexes, the old document is loaded
   (ignoring its expiry, so an expired document's postings are removed too)
   and `IndexManager.buildIndexOps` produces the posting deletes and inserts.
   The value operation is appended to the same list. A TTL reclamation
   re-reads its key here and is skipped if the key was rewritten since it
   was seen expired.
2. **`StorageEngine.writeBatch(ops)` — the durability point.** The WAL append
   inside it returns only when the batch is durable per the sync mode. The
   batch is atomic: after a crash either all of it or none of it is visible,
   so a document is never visible without its index postings.
3. **Optional escalation.** A `sync:` override stronger than the database
   default pushes the WAL to the OS or fsyncs it here.
4. **Cache.** Only now. The cache stores the plaintext record envelope — never
   ciphertext, and never before durability, so a failed write cannot leave a
   phantom entry. A `get` whose storage read overlapped a write of the same
   key does not fill the cache, so it can never put back an older value.
5. **Events.** `ChangeStreamHub.publish` for every mutation.

### Transactions and index maintenance

A commit runs inside the pipeline's lock. Validation, the transaction's
values and their index postings form one atomic `writeBatch`, then the cache
and change events are updated, all before any other write can run. A crash
can therefore never leave a committed document without its postings, and a
plain `put` can never interleave with a commit and leave the cache or an
index disagreeing with storage.

## Key space and the reserved 0x00 prefix

| Prefix | Contents |
| --- | --- |
| `0x00 'i' 'd' 'x' 0x00 ...` | secondary index postings |
| `0x00 'i' 'd' 'x' 'm' 0x00 ...` | index metadata |
| anything else | user keys |

`ReaxDB.encodeKey` rejects an empty key and any key whose first UTF-8 byte is
`0x00` with `InvalidKeyException`. All iteration APIs start at byte `0x01`, so
internal keys are structurally invisible to `scan`, `scanPrefix`, `keys`,
`range`, `exportTo` and `info().entryCount`.

Index postings are keyed by `(index, encoded field values, document id)` with
an empty value, so inserting or removing one posting is a single key write —
never a read-modify-write of a posting list blob.

## Storage engine

- Leveled LSM tree. Writes go to the WAL and then an in-memory memtable.
- A full memtable is *sealed*: it becomes read-only and a fresh one takes
  the writes. Since 2.5.0 the sealed memtable is flushed to an L0 SSTable,
  and the levels are compacted, in the background, after the write that
  sealed it has returned. The WAL is checkpointed only after the SSTable and
  the manifest describing it are on disk, and only up to the last entry of
  that memtable, so a crash at any point loses nothing.
- At most two sealed memtables wait for their flush. A write that would add
  a third waits for the flush. If flushing keeps failing (a full disk, for
  example), writes fail with `StorageException` instead of growing memory
  without bound, and resume once a flush succeeds.
- Each SSTable carries a bloom filter and min/max key fences, so a point read
  skips files that cannot contain the key.
- Reads look in the active memtable, then the sealed ones from newest to
  oldest, then the levels. `scan` merges all of them, honouring tombstones
  with newest-wins. It is the single source of truth for iteration.
- `StorageStats.immutableMemtableCount` is the number of sealed memtables
  waiting for their flush.
- `flush()` waits for background work, then persists every memtable and
  checkpoints the WAL. `compact()` flushes and then compacts every level until
  size targets are met. `close()` waits for background work too.

Both `flush()` and `compact()` are serialized against the export snapshot and
the write pipeline, so a snapshot scan can never race a compaction that
deletes the files it is reading.

## Cache

One LRU cache with per-entry TTL, bounded by entry count and by memory.

- It stores exactly one representation: the **plaintext record envelope**,
  after decryption and before deserialization. This makes the 1.x
  double-decrypt bug (put cached ciphertext, get cached plaintext)
  structurally impossible.
- A `get` that finds an expired entry removes it and counts one miss and one
  expiration. One logical lookup is one hit or one miss, never three.
- Prefix invalidation checks every cached key, so it is `O(n)` in the size of
  the cache.

`db.cacheStats` reports hits, misses, evictions, expirations, entry count,
memory and hit ratio.

Every cache hit still decodes the envelope (for a document, a `jsonDecode`),
and a database larger than `cacheMaxEntries` mostly misses. When reads matter
more than memory, keep every value in memory instead.

## Keeping every value in memory

```dart
final db = await ReaxDB.open(path: '/data/app', keepInMemory: true);

final user = db.getSync<Map<String, dynamic>>('user:1'); // no await
```

Added in 2.5.0. With `keepInMemory: true` the database keeps every entry in
memory, like a Hive box. Each value is decoded the first time it is read and
stays decoded:

- **Reads come from memory.** `get`, `getSync`, `getBatch`, `exists`,
  `scan`, `scanPrefix`, `keys`, `range`, `info` and queries never touch the
  disk, and decode a value only the first time it is read. The record cache
  is not used, so `cacheStats` stays at zero.
- **Writes are unchanged.** Each write goes to the write-ahead log first,
  with the same durability as without this option. Memory is updated after
  the durability point, in the same pipeline step as the cache would be, so
  a read never sees a write that is not on disk. An indexed write also takes
  the previous document from memory instead of reading it from disk.
- **Values are yours to change.** Changing a map or a list you read never
  changes the stored value, nor what anyone else has read. The copy is made
  when you first change something (2.8.1), so reading costs almost nothing,
  whatever the size of the value. The value you pass
  to `put` is not kept either: memory holds the value decoded from what was
  written, with exactly the types a read from disk returns (`List<int>`
  reads back as `Uint8List`, maps as `Map<String, dynamic>`).
- **Scans are snapshots.** A scan sees the entries as they were when it
  started, as a scan of the storage engine does.
- **Expiry works the same.** An expired entry reads as absent and is
  reclaimed through the write pipeline. It stays in memory until then,
  because memory mirrors exactly what is stored.
- **`getSync`** reads one value without a `Future`, for example in a
  Flutter `build` method. It throws `UnsupportedApiException` on a database
  opened without `keepInMemory`.
- **`scanSync` and `scanPrefixSync`** (2.8.1) are `scan` and `scanPrefix`
  without a stream, and the fastest way through many entries:

  ```dart
  var total = 0;
  for (final entry in db.scanPrefixSync<Map<String, dynamic>>('order:')) {
    total += entry.value['total'] as int;
  }
  ```

  They read each entry when the loop gets to it, so stopping early costs
  nothing. You may write inside the loop: entries it has not reached yet are
  found as they are by then. Use `.toList()` for the entries of one moment.
  A long loop keeps the isolate busy, as any other loop does.

The costs:

- **Opening reads and decrypts every entry**, so it takes time in
  proportion to the data. Decoding waits for the first read of each value,
  so the first query over everything is slower than the next ones. See
  [BENCHMARKS.md](BENCHMARKS.md) for measured times.
- **Memory grows with the data**: roughly the size of the decoded values,
  plus a key and two references per entry. Measure your own data before
  using this on large databases on a phone.

Use it for data that fits comfortably in memory and is read far more often
than it is written: settings, a user's documents, a catalogue. Keep the
default for large databases or data that is mostly written.

## Running the engine in a background isolate

```dart
final db = await ReaxDB.open(
  path: '/data/app',
  background: true,
  keepInMemory: true, // optional: values stay in this isolate
);
```

Added in 2.6.0. Dart runs everything in an isolate on one thread. Flushes
and compactions already run after the write that triggers them, but in the
same isolate, so a long compaction still takes the thread from a Flutter UI
for several milliseconds at a time. With `background: true` the engine runs
in an isolate of its own: the write-ahead log, the LSM tree, flushes,
compactions, encryption and decryption, value encoding, the record cache,
secondary indexes and transactions. The isolate that opened the database
only exchanges messages with it.

The object returned is an ordinary `ReaxDB`, and everything else in this
guide applies unchanged: durability, isolation levels, the write pipeline,
errors. The option is off by default.

How each part behaves:

- **Calls** are messages to the engine and back. Values are copied by the
  VM when they are sent (both isolates belong to one isolate group, so no
  codec is involved), and each call costs a round trip of a few
  microseconds. A value the VM cannot send (one holding a `ReceivePort`, for
  example) fails with `SerializationException`, as a value the codec cannot
  encode does.
- **Order is kept.** The engine sends the effects of a call (memory
  updates, change events, log records) before its reply. When an awaited
  write returns, `getSync` and every change-stream listener have already
  seen it.
- **`keepInMemory`** keeps the values in the CALLING isolate, so `getSync`
  stays synchronous: `get`, `getSync`, `getBatch`, `exists`, `scan`,
  `scanPrefix`, `keys` and `range` never wait for the engine. The engine
  loads them at open, decrypts them, and sends every committed write
  afterwards, including transactions and TTL reclamation. The engine itself
  does not keep a second copy: its queries read the LSM tree and its cache.
- **Change streams** are delivered by a hub in the calling isolate, with
  the same buffering, pause and `ChangeStreamOverflowException` as without
  this option. The engine forwards an event only while some subscription
  wants it, and only once even when several patterns match.
- **Transactions.** The body runs in the calling isolate, in the zone that
  called `transaction`, against a `ReaxTransaction` whose reads and writes
  go to the engine. The engine decides commits and retries exactly as
  before, so a conflict runs the body again. The value the body returns
  never crosses isolates, and an error the body throws is rethrown as the
  same object.
- **Queries** run in the engine, with its indexes: the builder's conditions
  are sent when `find`, `count`, `update` or another terminal method runs.
- **Callbacks stay here.** `onUpgrade` runs in the calling isolate with the
  database, and the `logOutputs` you pass receive the engine's records
  there, filtered by `logLevel` and by later changes to `db.logger`.
- **Statistics.** `cacheStats`, `storageStats`, `transactionStats` and
  `statistics()` are synchronous, so they return the counters as of the
  engine's last reply. Each reply carries them.
- **Locking** is unchanged: the engine takes the same locks, and a second
  open of the same path in the calling isolate fails as before.
  `ReaxDB.closeAll()` closes background databases too.
- **Closing** waits until the engine isolate has exited. If the engine
  isolate dies without being closed, calls in flight and later calls fail
  with `StorageException`, and the change streams end (a new `watch` then
  throws `DatabaseClosedException`).
- **Ending without closing.** If the isolate that opened the database ends
  without calling `close()`, the engine closes the database and exits, so the
  path can be opened again a moment later.
- **Nothing keeps the process alive.** The calling isolate's port keeps it
  alive only while a call is waiting for its reply, and there are no
  timers. A program that returns from `main` without closing a background
  database exits, as it does with a local one.

The costs. With `keepInMemory`, opening briefly holds the values twice,
while the engine hands its loaded copy to the calling isolate. Every call
pays the round trip, so sequential small writes with
`SyncMode.none` and reads without `keepInMemory` are slower than in the same
isolate. Durable writes, which wait for an `fsync`, and batches are about
the same. The calling isolate is then free for all but a few milliseconds
at a time; what remains is mostly garbage collection, which an isolate group
shares. See [BENCHMARKS.md](BENCHMARKS.md#background-isolate) for measured
numbers.

Use it in a Flutter app that writes while the UI runs: imports, sync
engines, logging. A command-line tool or a server gains little from it.
`importFrom` returns a database in the calling isolate; reopen it with
`background: true` if you need that.

## On the web

Added in 2.8.0. The package runs in a browser compiled to JavaScript or to
WebAssembly. The API, the queries, the transactions and the encryption format
are the same; what is under them changes.

- **Storage.** Each database is an IndexedDB database named after `path`. All
  its entries are read into memory when it opens, and reads are served from
  there. A write, a batch or a transaction is one IndexedDB transaction, so all
  of it is saved or none. There is no log, no compaction and no cache.
- **Durability.** With `SyncMode.full` the browser is asked to flush the
  transaction to disk before the write returns (`durability: 'strict'`). The
  other modes leave that to the browser.
- **One tab at a time.** A lock (Web Locks) belongs to the tab that has the
  database open. Another tab that opens it waits a second, in case the first
  one is being reloaded, and then gets a `DatabaseLockedException`.
- **Secure pages.** Browsers offer Web Locks and Web Crypto only over https and
  on localhost. On another page nothing keeps two tabs apart, and deriving the
  key of a passphrase blocks the page for some seconds.
- **Space.** The browser decides how much a site can store, and may delete the
  data of sites that are rarely used. Ask it not to with
  `navigator.storage.persist()`. A write that does not fit throws a
  `StorageException` and changes nothing.
- **Numbers in JavaScript.** There, every number is a double: `5.0` is read back
  as the int `5`, and integers beyond 2^53 are not exact. In WebAssembly they
  are the same as on other platforms.
- **Not available:** `exportTo`, `importFrom` and `FileLogOutput`, because there
  are no files. Use `exportToBytes` and `importFromBytes`; the archives are the
  same, so a backup made on a phone can be restored in a browser.
  `background: true` is accepted and does nothing.

`ReaxDB.databaseExists(path)` and `ReaxDB.deleteDatabase(path)` work on every
platform.

## Queries, indexes and the total order

All value comparisons — conditions, `orderBy`, aggregation, `distinct`,
joins — use one total order:

```text
null < false < true < numbers < strings < lists < maps < other
```

`int` and `double` share one numeric space, so `whereEquals('n', 5)` matches
`5.0`, and `-0.0` equals `0`. Strings order by UTF-8 bytes, lists compare
element-wise, maps compare by sorted key/value pairs, and anything else
compares by `toString()`. The comparator is `memcmp` of the index encodings,
refined for large integers (below), so the indexed path and the scan path
agree.

Integers with magnitude above 2^53 share a double encoding with their
neighbours. Comparisons break such ties exactly (2^53 + 1 is greater than
2^53), and the index planner scans an inexact bound inclusively, so the index
returns a superset and the exact re-filter of loaded documents decides.

Comparisons across types follow the total order: `whereGreaterThan('age', 5)`
matches a document whose `age` is the string `'old'` (strings sort after
numbers), and `whereLessThan('age', 50)` matches documents with no `age` (null
sorts first). Add a type condition if your data mixes types.

Without `orderBy`, the order of results, and therefore which documents a
`limit` returns, depends on whether an index served the query. Add `orderBy`
when it matters. Documents with equal values are then ordered by id, so pages
made with `offset` and `limit` never repeat or skip one.

A query reads while other writes go on. The index is read as one snapshot,
`whereIn` included, and each candidate is then loaded and checked as it is at
that moment. A document that matches all along is always found. One that is
changed during the query is judged by its old or its new content.

`count()` without conditions counts keys, so it includes values stored under
`collection:` that are not documents. `update` sets top-level fields; a dotted
name such as `address.city` is stored as a field with that name.

`whereAny` takes alternatives, each a function that adds conditions to the
query it is given. A document has to satisfy at least one of them, besides the
other conditions. Alternatives can be nested, an empty list matches nothing,
and one without conditions matches everything. Indexes are used when one serves
the other conditions, or when every alternative has one that serves it.

### Watching a query

`query.watch()` returns a stream with the result now and after every change
that affects it. It works with every condition, `orderBy`, `limit` and joins,
and each listener has its own run.

- Changes that cannot alter the result do not run the query, and changes that
  come together run it once. A slow query rests as long as it takes, so it
  never uses the thread all the time.
- A document that expires leaves the result when it does.
- While the subscription is paused nothing runs. On resume it runs once if
  something changed.
- An error is delivered and the stream goes on. It ends when the database
  closes, also through `rekey`.

`collection.watchQuery((query) => query.whereEquals(...))` does the same with
typed objects.

### Unique indexes

`createIndex(collection, fields, unique: true)` refuses a write that would give
two documents the same values in `fields`, with a `UniqueConstraintException`
that names both ids. It is checked inside the write pipeline, so two writes at
the same time cannot both pass.

- A document in which one of the fields is null or missing is never refused.
- Values are equal as in `whereEquals`: `5` and `5.0` are the same.
- A batch or transaction is checked as a whole, so it can swap two values.
  When it is refused, nothing of it is written.
- An expired document does not count.
- Creating the index fails when there are repeated values already.
- `importEntries` reports a refused entry and goes on.
- Backups keep the index and that it is unique.

Collection names must not contain `:`, because document keys are
`collection:id` and are split at the first `:`. `query`, `collection` and
`createIndex` reject such names with `QueryException`.

`IndexManager.candidateIds` returns `null` when no index can serve any
condition (the caller scans) and an empty set when an index was consulted and
nothing matched. Those two cases are never conflated. Candidates are
streamed, so a `limit` without `orderBy` (and `findOne`) stops the index scan
as soon as enough documents matched.

`count()` without conditions iterates keys only. With conditions it loads and
checks every candidate document.

Compound indexes are used for an equality prefix plus one trailing range or
`whereIn` component, in field order.

Secondary index changes follow the same rules: `createIndex` registers the
index under the pipeline lock and backfills in chunks, re-reading every
document under the lock so a document changed during the backfill is indexed
by its current version. `dropIndex` removes the index metadata first, so a
crash midway leaves only orphaned postings (cleared by the next
`createIndex` of that index), never an index that reloads incomplete.

## Encryption

Values are wrapped in a self-describing envelope:

```text
byte 0      envelope version (0x02; 0x01 envelopes written by 2.0.0 still read)
byte 1      algorithm id (0x01 = XOR obfuscation, 0x02 = AES-256-GCM)
AES-GCM:    bytes 2..13  random 96-bit IV from Random.secure()
            bytes 14..   ciphertext || 16-byte authentication tag
```

`EncryptionConfig.obfuscation` exists and is honestly named: repeating-key XOR
is **not** encryption, provides no confidentiality and no integrity, and must
not be used for sensitive data.

Details:

- The GCM authentication tag is 128 bits and the IV is a fresh 96-bit value
  from `Random.secure()` per value.
- Decryption validates the envelope version and that the stored algorithm id
  matches the configured algorithm before attempting anything.
- Authentication failure (tampering or a wrong key) throws
  `EncryptionException`. There is no path that returns partially decrypted
  bytes.
- `KeyDerivation.defaultIterations` is 210,000 (the 2023+ OWASP figure for
  PBKDF2-HMAC-SHA256) and `minIterations` is 1,000. Lower values are rejected.
  Tests may pass a low count explicitly; production code should not.
- The salt is per database, generated with `Random.secure()` on first open and
  stored in `reaxdb.meta` together with the iteration count.
- Every value is authenticated together with its key (GCM associated data),
  so a ciphertext moved to another key fails to decrypt. Envelopes written
  by 2.0.0 (version 0x01, without associated data) are still read.
- The header stores a key check derived from the key, so a wrong key or
  passphrase is rejected at `open`. A 2.0.0 database gets one on its first
  open by 2.1, after the key has been proven against a stored value.
- PBKDF2 runs on a background isolate (`Isolate.run`); at 210,000 iterations
  it takes about 1.5 s in an AOT build on an Apple M-series machine, more on
  phones, once per open.
- Only values are encrypted. Keys, index postings (which contain the indexed
  field values) and the header are plaintext.

`db.encryptionInfo` reports the **effective** algorithm, never a requested one.

### Changing the key

`db.rekey(newConfig)` (2.5.0) re-encrypts every value and returns the
database opened with `newConfig` and the options it was opened with. The
instance it is called on is closed. `changePassphrase(newPassphrase)` is
`rekey` with a passphrase configuration. Both also work to start
encrypting a database, and `rekey(EncryptionConfig.none())` removes
encryption.

How it works, and what it guarantees:

- The data is exported to an archive next to the database, encrypted with
  a random key that exists only in memory, then restored into a temporary
  directory that replaces the database once complete. No plaintext reaches
  the disk, even when removing encryption from a database that has it.
- A crash at any point leaves a database that opens with either the old
  configuration or the new one, never a mix. Open with the new one first if
  you do not know whether a rekey finished.
- Every value is written again, so values written by 2.0.0 (envelope
  version 0x01, not bound to their key) are bound to it afterwards.
- It needs free space for about two more copies of the data.
- On failure the database keeps its old configuration. The instance stays
  closed; open the database again.

## TTL and expiry

```dart
await db.put('session:abc', token, ttl: const Duration(minutes: 30));
await db.put('promo', banner, expiresAt: DateTime(2027, 1, 1));
```

An expired entry reads as absent: `get` returns null, `exists` returns false,
and iteration skips it. It is reclaimed lazily the next time it is read. Call
`db.purgeExpired()` to reclaim everything at once. The in-memory cache uses
the same expiry instant.

## Change streams

`db.watch(pattern)` streams `DatabaseChangeEvent`s. `*` matches everything,
`prefix*` matches by prefix, and a pattern without `*` is an exact key. For a
key or prefix that contains a `*` of its own, use `watchKey` or `watchPrefix`,
which take it literally. Events fire
only after the durability point, so they never announce a write that is not
on disk. `ReaxEntry.toString()` and `DatabaseChangeEvent.toString()` are
redacted: they never print key or value content.

A subscription that is paused or slower than the writes queues at most
`changeStreamBufferSize` events (10,000 by default, set on `ReaxDB.open`).
One more ends it with a `ChangeStreamOverflowException`, instead of using
unbounded memory or dropping events silently. Re-read what you need and
subscribe again.

## Logging and redaction

Loggers are per instance:

```dart
final db = await ReaxDB.open(
  path: 'data/app',
  logLevel: LogLevel.debug,
  logOutputs: [ConsoleLogOutput(), MemoryLogOutput()],
);
```

`ReaxLogger.root` remains available for code not tied to a database. The
top-level `logger` alias is deprecated, because it collides with
`package:logger`. `db.close()` closes the database's logger and
the outputs it owns.

File logging lives behind a separate entry point, so the main barrel's
surface stays small:

```dart
import 'package:reaxdb_dart/reaxdb_dart_io.dart';

final db = await ReaxDB.open(
  path: 'data/app',
  logOutputs: [FileLogOutput('logs/reaxdb.log')],
);
```

### No-PII policy

ReaxDB never logs key contents, value contents, encryption keys, passphrases
or derived key material, at any level including debug. When a message must
reference a key or value, use the redaction helpers:

```dart
Redaction.key('user:ada@example.com');  // key#3f2a9c1d(len=21)
Redaction.value({'a': 1});              // <redacted Map, 1 entries>
```

The key fingerprint is an HMAC-SHA256 under a random key chosen per isolate,
so the same key gives the same fingerprint within one run (log lines stay
correlatable), but a fingerprint cannot be reversed by hashing guesses such
as email addresses or phone numbers.

`ReaxEntry.toString()` and `DatabaseChangeEvent.toString()` are redacted the
same way, because those objects routinely end up in log lines and exception
messages.

## Concurrency model

A database is used from one isolate at a time: the one that opened it, or
with `background: true` its engine isolate, which serves the opener (see
[Running the engine in a background isolate](#running-the-engine-in-a-background-isolate)).
Within that isolate:

- The storage engine serializes every mutation, flush, compaction and close.
- The transaction manager serializes commits behind one mutex.
- The lock manager provides shared/exclusive key locks with upgrade support
  and cycle-based deadlock detection.
- The database facade serializes pipeline writes against export, flush,
  compaction and close.

Concurrent `await`ed calls from the same isolate are safe. A second open of
an open database fails with `DatabaseLockedException`, whether it comes from
another process, another isolate of this process, or a symlinked or
differently cased path in this isolate. A `flock` on `<path>/LOCK.flock`
(through `dart:ffi`) belongs to one open file, not to the whole process, so
it excludes other isolates and aliases; the `dart:io` advisory lock on
`<path>/LOCK` excludes other processes, including ReaxDB 2.0. They are on
separate files because closing any descriptor of a file drops all of the
process's `fcntl` locks on it. On Windows the `dart:io` lock alone gives the
same guarantee. If
an isolate that holds a database dies without closing it, the lock is
released when that isolate's memory is reclaimed; close databases
explicitly.

On iOS, keep the database in the app's own container. The system ends an app
that is suspended while it holds a file lock in a shared App Group container,
so a database placed there has to be closed before the app goes to the
background.

## Operational notes

### Choosing a sync mode

- `SyncMode.full` — financial records, anything where losing the last
  acknowledged write is unacceptable. Default.
- `SyncMode.os` — caches and derived data that must survive a crash of your
  process but can be rebuilt after a power cut.
- `SyncMode.none` — throwaway data and benchmarks only.

Prefer batching over lowering the sync mode: `putBatch` costs one durability
barrier for the whole batch.

### Reclaiming space

Deleted and expired entries occupy space until compaction rewrites the level
that holds them. Call `db.compact()` during idle time after a large deletion,
and `db.purgeExpired()` if you rely heavily on TTL.

### Sizing the memtable

A larger `memtableSizeBytes` means fewer flushes and fewer L0 tables, at the
cost of a longer WAL replay on open and more resident memory. The 4 MB default
is a reasonable starting point for mobile.

### Backups

`exportTo` blocks writes for the duration of the scan. On a large database
schedule it when the application is idle. The archive is a single streamed
file with a verified SHA-256 digest, written to a temporary file and renamed
into place. It is plaintext unless you pass `encryption:`. Only the owner can
read the file (mode 0600; on Windows it inherits the folder's permissions).

Encryption hides the contents of a backup and proves that each record was
written with your key. It does not prove that the file is whole: someone who
can change it could take records out. If you restore backups from a place
others can write to, check the file itself first, for example against a
digest you keep elsewhere. When you pass `archiveEncryption`, an archive that
is not encrypted is refused.

`importFrom` verifies the digest over the whole file first, restores in
batches into a temporary sibling directory, recreates the indexes and only
then moves the result into place. Replacing an existing database takes two
renames. Since 2.5.0 a crash between them is recovered on the next open: a
complete restore (marked by a `RESTORE_COMPLETE` file written before the
swap) is moved into place, and otherwise the original goes back. With `overwrite: true` it replaces only a
ReaxDB database that no instance has open, never any other directory. Files
that are not ReaxDB's in the replaced directory are kept.
Archives written by 2.0 (format version 1) are still restored.

### Disk full and other I/O failures

A failed write (for example `ENOSPC`) throws `StorageException` and is not
applied: the write-ahead log is rolled back to the last complete record, so
the database stays readable and later writes succeed once space is free. The
exception is `sync:` stronger than the database's own mode: if only that extra
fsync fails, the write throws but stays applied, and reads show it. If a write
fails, cannot be undone because the disk refuses that too, and the process
ends before another write succeeds, the next open may find that write: all of
it, never a part. A
failure in background maintenance after a write is already durable (flushing
the memtable, compaction) does not fail that write; it is logged and retried
on a later write.

## Errors

Every failure is a subtype of the sealed `ReaxDbException`, so one `on
ReaxDbException` catches them all, and a `switch` over them is exhaustive:

| Exception | When |
| --- | --- |
| `DatabaseClosedException` | the database or one of its parts is closed |
| `DatabaseLockedException` | the database is already open somewhere else |
| `InvalidKeyException` | an empty key, or one that starts with `0x00` |
| `CorruptionException` | damaged files or archives |
| `EncryptionException` | a wrong key or passphrase, or tampered data |
| `TransactionConflictException` | a serializable or optimistic commit lost a race |
| `DeadlockException` | the lock manager found a cycle |
| `TransactionTimeoutException` | a lock wait exceeded `lockTimeout` |
| `SchemaVersionException` | a downgrade, a missing `onUpgrade`, or a 1.x database |
| `SerializationException` | a value that cannot be stored, or a read with the wrong type |
| `QueryException` | an invalid query or index definition |
| `UnsupportedApiException` | a 1.x API that 2.x cannot honour |
| `StorageException` | a file system failure, such as a full disk |
| `ChangeStreamOverflowException` | a change stream fell too far behind |

Nothing is swallowed into a `null` or an empty result.
