# ReaxDB example

A Flutter application that demonstrates the ReaxDB API, one screen per
feature. Each screen says what it shows, does it against a real database on
the device, and has its code one tap away (or next to it, on a wide window).

<img src="../doc/screenshots/desktop.png" width="736" alt="The example app on a desktop">

## Running it

```bash
cd example
flutter pub get
flutter run             # or: flutter run -d chrome
```

The example depends on the package through a path dependency (`../`), so it
always runs against the source in this repository. It runs on Android, iOS,
macOS, Windows, Linux and in a browser.

Databases are created under the application documents directory, in
`reaxdb_example/<demo>`. In a browser that is just their name. Every demo has
a database of its own and closes it when you leave its screen.

## What each screen demonstrates

| Screen | API |
| --- | --- |
| Home | `keepInMemory`, `scanSync`: records saved in any order, shown in key order |
| Look inside | `ReaxDB.open`, `info()`, `statistics()`, `cacheStats`, `storageStats`, `flush()`, `compact()`, `schemaVersion` with `onUpgrade` |
| Key/value basics | `ReaxDB.simple`, `SimpleReaxDB.put/get/putAll/getAll/query/watch` |
| Typed collections | `db.collection<T>(fromJson:, toJson:)`, compound `createIndex`, `find`, `watch` |
| Live queries | `query().watch()` in a `StreamBuilder`, `whereAny` for "or", `createIndex(unique: true)` and `UniqueConstraintException` |
| Speed | `keepInMemory`, `putBatch`, `getSync`, `scanPrefixSync` and an equality query, timed on the device |
| Background engine | `ReaxDB.open(background: true)`, and the longest wait between two frames with and without it |
| Iteration and scans | `scan`, `scanPrefix`, `keys`, `range`, `limit`, `reverse` |
| Expiring entries | `put(ttl:)`, `ReaxEntry.expiresAt`, `purgeExpired()` |
| Transactions | `transaction()`, `IsolationLevel.serializable`, rollback on throw, `compareAndSwap` |
| Backup and restore | `exportToBytes`, `ReaxDB.importFromBytes` into an AES-256 database, checksum rejection of a damaged archive |
| Durability modes | `SyncMode.none / os / full` measured on the device, and the per-write `sync:` override |
| Todo list | reverse prefix scans plus `watchPrefix` change streams |
| Chat | an append-only log rendered from a change stream, without polling |

Look inside also runs a real schema migration: it creates a scratch
database at version 1, reopens it at version 2 and shows the `onUpgrade`
callback rewriting the stored documents.

## Notes on the demos

- **Durability.** The durability screen measures how long writes take under
  each `SyncMode`. It measures the cost of durability, not durability itself:
  only killing the process or cutting power demonstrates what each mode
  actually survives, and the screen says so.
- **Speed.** Run it with `flutter run --release`. A debug build is several
  times slower, and says so on the screen.
- **Encryption.** Most demo databases are not encrypted, so the app starts
  quickly. Two screens use `EncryptionConfig.aes256`: the background engine,
  to give it heavy work, and the backup, which restores an archive into an
  encrypted database with a freshly generated 256-bit key. ReaxDB never derives a key from a database name;
  encryption always takes real key material through an `EncryptionConfig`.

## Tests

```bash
cd example
flutter analyze
flutter test
```

- `test/database_service_test.dart` exercises the ReaxDB calls the screens are
  built from against real files in a temporary directory: typed collections
  and compound indexes, ordered scans, TTL, transactions and rollback,
  export/import, schema upgrades, locking and key validation.
- `test/screens_smoke_test.dart` mounts every demo screen against a temporary
  database on a phone-sized surface, then unmounts it: each screen has to
  open, lay out without overflowing, and dispose cleanly. It also drives the
  home screen and the iteration, live query, speed, background and backup
  demos, and checks what they show.
- `test/widget_test.dart` covers the catalogue and the shared widgets.

The screenshots come from `flutter test tool/screenshots_test.dart`, which
leaves them in `build/screenshots`.

The code uses Roboto Mono, under the
[Apache License 2.0](assets/fonts/LICENSE).
