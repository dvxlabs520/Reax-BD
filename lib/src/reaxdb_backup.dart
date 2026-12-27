part of 'reaxdb.dart';

// Backup and restore archives for [ReaxDB.exportTo] and [ReaxDB.importFrom].
//
// Version 2 (written since 2.1), streamed so neither side holds the database
// in memory:
//
//   u32 magic "RXDB" | u16 version = 2 | u8 flags (bit 0: encrypted)
//   encrypted only:  u8 kdf (0 raw key, 1 PBKDF2) | PBKDF2 only: u8 salt
//                    length, salt, varint iterations | varint check length,
//                    key check token
//   varint metadata length | metadata JSON (schema version, indexes, ...)
//   records:         varint length (> 0) | record
//   varint 0         end of records
//   varint record count
//   32-byte SHA-256 of every byte before it
//
// A record is `varint key length | key | record envelope`; in an encrypted
// archive the whole record (key included) is one AES-256-GCM envelope. The
// checksum is verified over the whole file before anything is restored.
//
// Version 1 (2.0) held the whole body in one length-prefixed block and is
// still restored.

const int _archiveFlagEncrypted = 0x01;
const int _archiveKdfRawKey = 0;
const int _archiveKdfPbkdf2 = 1;
const int _archiveChunkBytes = 64 * 1024;
const int _archiveBatchSize = 500;
final Uint8List _archiveRecordAad = Uint8List.fromList(
  utf8.encode('reaxdb.backup.record'),
);

/// Collects the single digest a chunked SHA-256 conversion produces.
final class _DigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

/// Buffered writer that hashes everything it writes.
final class _ArchiveWriter {
  _ArchiveWriter(this._sink);

  final IOSink _sink;
  final _DigestSink _digest = _DigestSink();
  BytesBuilder _buffer = BytesBuilder(copy: false);

  late final ByteConversionSink _hash = sha256.startChunkedConversion(_digest);

  void addBytes(List<int> bytes) {
    _buffer.add(bytes);
    if (_buffer.length >= _archiveChunkBytes) _drain();
  }

  void addByte(int byte) => _buffer.addByte(byte);

  void addVarint(int value) => Varint.write(_buffer, value);

  void _drain() {
    final Uint8List chunk = _buffer.takeBytes();
    _hash.add(chunk);
    _sink.add(chunk);
    _buffer = BytesBuilder(copy: false);
  }

  /// Writes the trailing digest and flushes.
  Future<void> finish() async {
    _drain();
    _hash.close();
    _sink.add(_digest.value!.bytes);
    await _sink.flush();
  }
}

/// Buffered reader over an archive file.
final class _ArchiveReader {
  _ArchiveReader(this._file, this._path, this._end);

  final RandomAccessFile _file;
  final String _path;

  /// Offset of the trailing digest: reading stops before it.
  final int _end;
  int _position = 0;
  Uint8List _buffer = Uint8List(0);
  int _cursor = 0;

  int get position => _position - (_buffer.length - _cursor);

  Future<void> _fill(int needed) async {
    while (_buffer.length - _cursor < needed) {
      final int remaining = _end - _position;
      if (remaining <= 0) {
        throw CorruptionException(
          'Archive is truncated',
          path: _path,
          offset: position,
        );
      }
      final Uint8List chunk = await _file.read(
        remaining < _archiveChunkBytes ? remaining : _archiveChunkBytes,
      );
      if (chunk.isEmpty) {
        throw CorruptionException(
          'Archive is truncated',
          path: _path,
          offset: position,
        );
      }
      _position += chunk.length;
      final BytesBuilder merged = BytesBuilder(copy: false)
        ..add(Uint8List.sublistView(_buffer, _cursor))
        ..add(chunk);
      _buffer = merged.takeBytes();
      _cursor = 0;
    }
  }

  Future<int> readByte() async {
    await _fill(1);
    return _buffer[_cursor++];
  }

  Future<Uint8List> readBytes(int length) async {
    await _fill(length);
    final Uint8List out = Uint8List.fromList(
      Uint8List.sublistView(_buffer, _cursor, _cursor + length),
    );
    _cursor += length;
    return out;
  }

  Future<int> readUint(int bytes) async {
    int value = 0;
    for (int i = 0; i < bytes; i++) {
      value = (value << 8) | await readByte();
    }
    return value;
  }

  Future<int> readVarint() async {
    int result = 0;
    int shift = 0;
    for (int i = 0; i < Varint.maxBytes; i++) {
      final int byte = await readByte();
      result |= (byte & 0x7f) << shift;
      if (byte < 0x80) return result;
      shift += 7;
    }
    throw CorruptionException(
      'Malformed length in archive',
      path: _path,
      offset: position,
    );
  }

  bool get atEnd => position >= _end;
}

/// The archive cipher, or null for a plaintext archive.
///
/// Only AES-256 is accepted: a backup is the copy most likely to leave the
/// device, so the obfuscation config is refused rather than offered.
Future<EncryptionEngine?> _archiveEngine(
  EncryptionConfig config,
  Uint8List? salt,
) async => switch (config) {
  NoEncryptionConfig() => null,
  // Off this isolate: deriving a key from a passphrase takes long enough to
  // freeze a user interface.
  Aes256KeyConfig() || Aes256PassphraseConfig() =>
    await EncryptionEngine.create(config, kdfSalt: salt),
  ObfuscationConfig() => throw const EncryptionException(
    'Backups can be encrypted with AES-256 only. XOR obfuscation is not '
    'encryption; use EncryptionConfig.aes256(...) or '
    'EncryptionConfig.aes256FromPassphrase(...).',
  ),
};

Future<int> _exportArchive(
  ReaxDB db,
  String archivePath,
  EncryptionConfig encryption,
) async {
  final Uint8List? salt = encryption is Aes256PassphraseConfig
      ? KeyDerivation.generateSalt()
      : null;
  final EncryptionEngine? cipher = await _archiveEngine(encryption, salt);

  final File target = File(archivePath);
  await target.parent.create(recursive: true);
  final File temporary = File(
    '$archivePath.tmp-${DateTime.now().microsecondsSinceEpoch}',
  );
  // Owner-only before any data is written: an archive may be plaintext.
  await temporary.create();
  restrictToOwner(temporary.path, directory: false);
  final IOSink sink = temporary.openWrite();
  int entries = 0;
  try {
    final _ArchiveWriter out = _ArchiveWriter(sink);
    final ByteData head = ByteData(7)
      ..setUint32(0, ReaxDB.archiveMagic, Endian.big)
      ..setUint16(4, ReaxDB.archiveVersion, Endian.big)
      ..setUint8(6, cipher == null ? 0 : _archiveFlagEncrypted);
    out.addBytes(head.buffer.asUint8List());
    if (cipher != null) {
      if (encryption is Aes256PassphraseConfig) {
        out
          ..addByte(_archiveKdfPbkdf2)
          ..addByte(salt!.length)
          ..addBytes(salt)
          ..addVarint(encryption.iterations);
      } else {
        out.addByte(_archiveKdfRawKey);
      }
      final Uint8List check = cipher.createKeyCheck();
      out
        ..addVarint(check.length)
        ..addBytes(check);
    }

    final Uint8List metadata = Uint8List.fromList(
      utf8.encode(
        jsonEncode(<String, dynamic>{
          'schemaVersion': db._header.schemaVersion,
          'createdAtMs': DateTime.now().millisecondsSinceEpoch,
          'indexes': <Map<String, dynamic>>[
            for (final IndexDefinition d in db._indexes.listIndexes())
              <String, dynamic>{'collection': d.collection, 'fields': d.fields},
          ],
        }),
      ),
    );
    out
      ..addVarint(metadata.length)
      ..addBytes(metadata);

    await for (final KeyValue pair in db._storage.scan(
      startKey: ReaxDB._userKeySpaceStart,
    )) {
      final BytesBuilder record = BytesBuilder(copy: false);
      Varint.write(record, pair.key.length);
      record
        ..add(pair.key)
        ..add(db._toEnvelope(pair.value, pair.key));
      final Uint8List plain = record.takeBytes();
      final Uint8List stored = cipher == null
          ? plain
          : cipher.encrypt(plain, associatedData: _archiveRecordAad);
      out
        ..addVarint(stored.length)
        ..addBytes(stored);
      entries++;
    }
    out
      ..addVarint(0)
      ..addVarint(entries);
    await out.finish();
    await sink.close();
    await temporary.rename(target.path);
    syncDirectory(target.parent.path);
  } catch (_) {
    await sink.close().catchError((Object _) {});
    if (await temporary.exists()) await temporary.delete();
    rethrow;
  }
  await db._logger.info('Exported $entries entries to $archivePath');
  return entries;
}

/// Verifies the trailing SHA-256 of the archive at [file] by streaming it.
Future<void> _verifyArchiveDigest(File file, int length, int version) async {
  if (version == 1) return _verifyVersion1Digest(file, length);
  final _DigestSink digest = _DigestSink();
  final ByteConversionSink hash = sha256.startChunkedConversion(digest);
  final RandomAccessFile handle = await file.open();
  try {
    int offset = 0;
    final int bodyEnd = length - 32;
    while (offset < bodyEnd) {
      final int size = bodyEnd - offset < _archiveChunkBytes
          ? bodyEnd - offset
          : _archiveChunkBytes;
      final Uint8List chunk = await handle.read(size);
      if (chunk.isEmpty) break;
      hash.add(chunk);
      offset += chunk.length;
    }
    hash.close();
    await _checkTrailer(handle, bodyEnd, digest.value!, file.path);
  } finally {
    await handle.close();
  }
}

/// ReaxDB 2.0 hashed only the metadata and the body, not the header or the
/// lengths in front of them.
Future<void> _verifyVersion1Digest(File file, int length) async {
  final _DigestSink digest = _DigestSink();
  final ByteConversionSink hash = sha256.startChunkedConversion(digest);
  final RandomAccessFile handle = await file.open();
  try {
    final int bodyEnd = length - 32;
    final _ArchiveReader reader = _ArchiveReader(handle, file.path, bodyEnd);
    await reader.readBytes(6);
    hash.add(await reader.readBytes(await reader.readVarint()));
    int remaining = await reader.readVarint();
    while (remaining > 0) {
      final int size = remaining < _archiveChunkBytes
          ? remaining
          : _archiveChunkBytes;
      hash.add(await reader.readBytes(size));
      remaining -= size;
    }
    hash.close();
    if (!reader.atEnd) {
      throw CorruptionException(
        'Archive trailer is malformed',
        path: file.path,
        offset: reader.position,
      );
    }
    await _checkTrailer(handle, bodyEnd, digest.value!, file.path);
  } finally {
    await handle.close();
  }
}

/// Throws unless the 32 bytes of [handle] at [offset] are [digest].
Future<void> _checkTrailer(
  RandomAccessFile handle,
  int offset,
  Digest digest,
  String path,
) async {
  await handle.setPosition(offset);
  final Uint8List expected = await handle.read(32);
  final List<int> actual = digest.bytes;
  for (int i = 0; i < 32; i++) {
    if (i >= expected.length || actual[i] != expected[i]) {
      throw CorruptionException(
        'Archive checksum mismatch: the file is damaged or truncated',
        path: path,
        offset: offset,
      );
    }
  }
}

/// Retries [action] while Windows reports a sharing violation.
///
/// Windows refuses to rename or delete a file that any process still has
/// open, and antivirus scanners and the search indexer open freshly written
/// files for a moment. Elsewhere [action] runs once.
Future<void> _retryWhileBusy(Future<void> Function() action) async {
  for (int attempt = 1; ; attempt++) {
    try {
      await action();
      return;
    } on FileSystemException {
      if (!Platform.isWindows || attempt >= 20) rethrow;
      await Future<void>.delayed(Duration(milliseconds: 25 * attempt));
    }
  }
}

/// Throws unless [path] may receive a restored database: it must be absent
/// or empty, or, with [overwrite], hold a ReaxDB database.
Future<void> _checkRestoreTarget(String path, bool overwrite) async {
  final Directory target = Directory(path);
  if (!await target.exists() || await target.list().isEmpty) return;
  if (!overwrite) {
    throw DatabaseLockedException(
      'Target directory "$path" is not empty. Pass overwrite: true to '
      'replace the ReaxDB database in it.',
      path: path,
    );
  }
  if (!await File(p.join(path, ReaxDB.headerFileName)).exists()) {
    throw DatabaseLockedException(
      'Target directory "$path" is not empty and is not a ReaxDB database. '
      'importFrom only replaces ReaxDB databases; choose an empty or new '
      'directory.',
      path: path,
    );
  }
}

/// Moves a restored database from [staging] to [path], replacing what is
/// there only when [overwrite] allows it and the target is a ReaxDB
/// database (or empty), under that database's own lock.
/// File written into a staging directory once its restore is complete,
/// before it is moved into place. It tells [_recoverInterruptedRestore]
/// that the staged database may finish replacing the original.
const String _restoreCompleteMarker = 'RESTORE_COMPLETE';

/// Finishes or undoes a restore into [path] that a crash interrupted while
/// swapping directories, so the next open never sees an empty database.
///
/// It acts only when [path] holds no database (no header file), which
/// happens exactly when the swap stopped between moving the original away
/// and moving the restored copy in. A complete restore is then moved into
/// place; without one, the original goes back. Files something else created
/// in [path] meanwhile are kept.
///
/// When [path] holds a database, original copies left behind by a finished
/// swap are deleted, and so is what an interrupted restore or rekey left
/// next to it, once old enough that no process can still be using it.
///
/// When [path] is a link, all of this happens where it points, as in
/// [_importArchive].
Future<void> _recoverInterruptedRestore(String path) async {
  final String absolute = p.absolute(await _followLink(path));
  final Directory parent = Directory(p.dirname(absolute));
  if (!await parent.exists()) return;
  final String base = p.basename(absolute);
  final List<Directory> staged = <Directory>[];
  final List<File> rekeyArchives = <File>[];
  final List<Directory> replaced = <Directory>[];
  // Windows paths compare without regard to case (and the canonical path
  // is lowercased there).
  bool startsWith(String name, String prefix) => Platform.isWindows
      ? name.toLowerCase().startsWith(prefix.toLowerCase())
      : name.startsWith(prefix);
  await for (final FileSystemEntity entity in parent.list()) {
    final String name = p.basename(entity.path);
    if (entity is File && startsWith(name, '$base.rekey-')) {
      rekeyArchives.add(entity);
    }
    if (entity is! Directory) continue;
    if (startsWith(name, '$base.importing-')) staged.add(entity);
    if (startsWith(name, '$base.replaced-')) replaced.add(entity);
  }
  if (staged.isEmpty && replaced.isEmpty && rekeyArchives.isEmpty) return;
  // The names end in a timestamp: the newest sorts last.
  int byName(Directory a, Directory b) => a.path.compareTo(b.path);
  staged.sort(byName);
  replaced.sort(byName);

  final Directory target = Directory(absolute);
  final bool targetMissing = !await File(
    p.join(absolute, ReaxDB.headerFileName),
  ).exists();
  if (targetMissing) {
    Directory? complete;
    for (final Directory dir in staged.reversed) {
      if (await File(p.join(dir.path, _restoreCompleteMarker)).exists()) {
        complete = dir;
        break;
      }
    }
    final Directory? source =
        complete ?? (replaced.isEmpty ? null : replaced.last);
    if (source == null) return;
    if (await target.exists()) {
      // Nobody holds a lock on a directory without a database.
      await _moveEntries(target, source, owned: _isLockEntry);
      await _retryWhileBusy(() => target.delete(recursive: true));
    }
    await _retryWhileBusy(() => source.rename(absolute));
    syncDirectory(parent.path);
    if (identical(source, complete)) staged.remove(source);
    replaced.remove(source);
  }
  final File marker = File(p.join(absolute, _restoreCompleteMarker));
  if (await marker.exists()) await marker.delete();
  // The database is in place, so nothing below may keep it from opening:
  // what cannot be deleted now is tried again by the next open.
  Future<void> bestEffort(Future<void> Function() cleanup) async {
    try {
      await cleanup();
    } on FileSystemException {
      // See above.
    }
  }

  for (final Directory old in replaced) {
    await bestEffort(() => _discardReplaced(old, absolute));
  }
  // A rekey archive is encrypted with a key that died with its process. A
  // staged restore is complete or not, but the database in place is newer
  // knowledge than either; left behind, it would come back if the user
  // deleted the database later.
  for (final FileSystemEntity leftover in <FileSystemEntity>[
    ...rekeyArchives,
    ...staged,
  ]) {
    if (_isAbandoned(leftover.path)) {
      await bestEffort(
        () => _retryWhileBusy(() => leftover.delete(recursive: true)),
      );
    }
  }
}

/// Where [path] points when it is a link, even to something that does not
/// exist (a restore through the link that a crash interrupted), else [path].
Future<String> _followLink(String path) async {
  // The bound is the usual one of operating systems, for a link to itself.
  for (int i = 0; i < 40 && await FileSystemEntity.isLink(path); i++) {
    final String parent = await Directory(
      p.dirname(p.absolute(path)),
    ).resolveSymbolicLinks();
    path = p.normalize(p.join(parent, await Link(path).target()));
  }
  return path;
}

/// How old a temporary file of a restore or rekey must be before it counts
/// as abandoned rather than in use by another process.
const Duration _abandonedAfter = Duration(days: 1);

/// Whether [path], whose name carries the time it was created in
/// microseconds (`...-<micros>` or `...-<micros>.rxdb`), is abandoned.
bool _isAbandoned(String path) {
  final String name = p.basename(path);
  final int? micros = int.tryParse(
    name.substring(name.lastIndexOf('-') + 1).replaceFirst('.rxdb', ''),
  );
  // A plausible time, so a directory of the user that happens to be called
  // `<database>.importing-2` is never taken for one of these.
  return micros != null &&
      micros > DateTime.utc(2024).microsecondsSinceEpoch &&
      DateTime.now().microsecondsSinceEpoch - micros >
          _abandonedAfter.inMicroseconds;
}

/// Whether [name] is a file or directory ReaxDB itself keeps in a database
/// directory.
bool _isDatabaseEntry(String name) =>
    _isLockEntry(name) ||
    name == ReaxDB.headerFileName ||
    name == _restoreCompleteMarker ||
    name.startsWith('${ReaxDB.headerFileName}.') ||
    LsmStorageEngine.ownsEntry(name);

bool _isLockEntry(String name) =>
    name == ReaxDB.lockFileName || name == _DatabaseLock.isolateLockFileName;

/// Moves every entry of [from] that is not [owned] to [to], under another
/// name when [to] already has an entry called the same.
Future<void> _moveEntries(
  Directory from,
  Directory to, {
  required bool Function(String name) owned,
}) async {
  if (!await from.exists()) return;
  await for (final FileSystemEntity entity in from.list(followLinks: false)) {
    final String name = p.basename(entity.path);
    if (owned(name)) continue;
    await to.create(recursive: true);
    String destination = p.join(to.path, name);
    if (await FileSystemEntity.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      destination =
          '$destination.kept-${DateTime.now().microsecondsSinceEpoch}';
    }
    await _retryWhileBusy(() => entity.rename(destination));
  }
}

/// Deletes [old], a database that a restore into [path] replaced, after
/// moving to [path] whatever in it is not ReaxDB's: files of the app, or
/// those of a 1.x database opened with [LegacyMigrationMode.off].
Future<void> _discardReplaced(Directory old, String path) async {
  await _moveEntries(old, Directory(path), owned: _isDatabaseEntry);
  await _moveEntries(
    Directory(p.join(old.path, 'wal')),
    Directory(p.join(path, 'wal')),
    owned: WriteAheadLog.ownsFile,
  );
  await _retryWhileBusy(() => old.delete(recursive: true));
}

Future<void> _installRestoredDatabase(
  Directory staging,
  String path,
  bool overwrite,
) async {
  // Checked again: the target may have changed while the archive restored.
  await _checkRestoreTarget(path, overwrite);
  final Directory target = Directory(path);
  if (await target.exists() && await target.list().isEmpty) {
    await _retryWhileBusy(target.delete);
  }
  if (!await target.exists()) {
    await _retryWhileBusy(() => staging.rename(path));
    syncDirectory(p.dirname(p.absolute(path)));
    await File(p.join(path, _restoreCompleteMarker)).delete();
    return;
  }
  // Taking the existing database's lock proves no instance has it open, so
  // it is never replaced underneath one. The lock is released before the
  // rename because Windows cannot rename a directory holding an open file.
  final _DatabaseLock lock = await _DatabaseLock.acquire(
    ReaxDB._canonicalize(path),
  );
  await lock.release();
  final String replaced =
      '$path.replaced-${DateTime.now().microsecondsSinceEpoch}';
  // A crash between these two renames leaves [path] missing; the next open
  // finishes the swap (see _recoverInterruptedRestore).
  await _retryWhileBusy(() => target.rename(replaced));
  await _retryWhileBusy(() => staging.rename(path));
  syncDirectory(p.dirname(p.absolute(path)));
  await File(p.join(path, _restoreCompleteMarker)).delete();
  await _discardReplaced(Directory(replaced), path);
}

Future<ReaxDB> _importArchive({
  required String archivePath,
  required String path,
  required EncryptionConfig encryption,
  required EncryptionConfig? archiveEncryption,
  required SyncMode syncMode,
  required bool overwrite,
}) async {
  // A trailing separator would put the temporary siblings inside [path]. A
  // link is followed: renaming would replace the link itself and leave the
  // old database, perhaps the unencrypted one, where it points.
  final String requested = p.normalize(path);
  path = await _followLink(requested);
  final File file = File(archivePath);
  if (!await file.exists()) {
    throw CorruptionException(
      'Archive not found: $archivePath',
      path: archivePath,
    );
  }
  final int length = await file.length();
  if (length < 6 + 32) {
    throw CorruptionException(
      'Archive is too small to be a ReaxDB export',
      path: archivePath,
    );
  }
  final RandomAccessFile probe = await file.open();
  final int magic;
  final int version;
  try {
    final ByteData head = ByteData.sublistView(await probe.read(6));
    magic = head.getUint32(0, Endian.big);
    version = head.getUint16(4, Endian.big);
  } finally {
    await probe.close();
  }
  if (magic != ReaxDB.archiveMagic) {
    throw CorruptionException(
      'Not a ReaxDB export archive (bad magic number)',
      path: archivePath,
      offset: 0,
    );
  }
  if (version != 1 && version != ReaxDB.archiveVersion) {
    throw CorruptionException(
      'Unsupported archive format version $version '
      '(supported: 1, ${ReaxDB.archiveVersion})',
      path: archivePath,
      offset: 4,
    );
  }
  // Nothing is written before the whole file checks out, or before the
  // target is known to be usable.
  await _verifyArchiveDigest(file, length, version);
  await _checkRestoreTarget(path, overwrite);

  // Restore into a sibling staging directory and move it into place only
  // once complete: a failure or a crash midway never leaves a half-restored
  // database at [path].
  final Directory staging = Directory(
    '${p.absolute(path)}.importing-${DateTime.now().microsecondsSinceEpoch}',
  );
  final RandomAccessFile handle = await file.open();
  ReaxDB? db;
  int schemaVersion = 1;
  try {
    final _ArchiveReader reader = _ArchiveReader(
      handle,
      archivePath,
      length - 32,
    );
    await reader.readBytes(6);
    EncryptionEngine? cipher;
    if (version >= 2) {
      final int flags = await reader.readByte();
      if (flags & _archiveFlagEncrypted != 0) {
        final int kdf = await reader.readByte();
        Uint8List? salt;
        if (kdf == _archiveKdfPbkdf2) {
          salt = await reader.readBytes(await reader.readByte());
          final int iterations = await reader.readVarint();
          final EncryptionConfig? given = archiveEncryption;
          if (given is Aes256PassphraseConfig &&
              given.iterations != iterations) {
            throw EncryptionException(
              'The archive was encrypted with $iterations PBKDF2 iterations '
              'but ${given.iterations} were given.',
            );
          }
        } else if (kdf != _archiveKdfRawKey) {
          throw CorruptionException(
            'Unknown archive key derivation $kdf',
            path: archivePath,
          );
        }
        final EncryptionConfig? given = archiveEncryption;
        if (given == null || given is NoEncryptionConfig) {
          throw const EncryptionException(
            'The archive is encrypted: pass the configuration it was exported '
            'with as archiveEncryption.',
          );
        }
        cipher = await _archiveEngine(given, salt);
        final Uint8List check = await reader.readBytes(
          await reader.readVarint(),
        );
        if (!cipher!.verifyKeyCheck(check)) {
          throw const EncryptionException(
            'Wrong key or passphrase for this archive.',
          );
        }
      }
    }

    if (cipher == null &&
        archiveEncryption != null &&
        archiveEncryption is! NoEncryptionConfig) {
      // Whoever can replace the file could swap an encrypted backup for
      // plain data of their own.
      throw const EncryptionException(
        'The archive is not encrypted, but archiveEncryption was given. If '
        'you trust the file, restore it without archiveEncryption.',
      );
    }

    final Map<String, dynamic> meta =
        jsonDecode(
              utf8.decode(await reader.readBytes(await reader.readVarint())),
            )
            as Map<String, dynamic>;
    schemaVersion = (meta['schemaVersion'] as int?) ?? 1;

    // Local even with debugOpenInBackground: the restore below writes
    // through this instance's own pipeline.
    db = await ReaxDB._openLocal(
      path: staging.path,
      encryption: encryption,
      syncMode: syncMode,
      schemaVersion: schemaVersion,
    );
    final ReaxDB restored = db;

    List<_Mutation> batch = <_Mutation>[];
    Future<void> flushBatch() async {
      if (batch.isEmpty) return;
      final List<_Mutation> chunk = batch;
      batch = <_Mutation>[];
      await restored._applyMutations(chunk);
    }

    void addRecord(Uint8List plain) {
      final (int keyLength, int keyRead) = Varint.read(plain, 0);
      final String key = decodeUtf8(
        Uint8List.sublistView(plain, keyRead, keyRead + keyLength),
      );
      final StoredRecord record = RecordEnvelope.decode(
        Uint8List.sublistView(plain, keyRead + keyLength),
      );
      batch.add(_Mutation.put(key, record.value, record.expiresAt));
    }

    if (version == 1) {
      // 2.0 archives: one length-prefixed body of `key, envelope` pairs.
      final int bodyLength = await reader.readVarint();
      final int bodyEnd = reader.position + bodyLength;
      while (reader.position < bodyEnd) {
        final int keyLength = await reader.readVarint();
        final Uint8List key = await reader.readBytes(keyLength);
        final Uint8List envelope = await reader.readBytes(
          await reader.readVarint(),
        );
        final BytesBuilder plain = BytesBuilder(copy: false);
        Varint.write(plain, keyLength);
        plain
          ..add(key)
          ..add(envelope);
        addRecord(plain.takeBytes());
        if (batch.length >= _archiveBatchSize) await flushBatch();
      }
    } else {
      int records = 0;
      while (true) {
        final int recordLength = await reader.readVarint();
        if (recordLength == 0) break;
        final Uint8List stored = await reader.readBytes(recordLength);
        records++;
        addRecord(
          cipher == null
              ? stored
              : cipher.decrypt(stored, associatedData: _archiveRecordAad),
        );
        if (batch.length >= _archiveBatchSize) await flushBatch();
      }
      final int expected = await reader.readVarint();
      if (records != expected) {
        throw CorruptionException(
          'The archive should hold $expected records but holds $records',
          path: archivePath,
        );
      }
    }
    await flushBatch();
    if (!reader.atEnd) {
      throw CorruptionException(
        'Archive trailer is malformed',
        path: archivePath,
        offset: reader.position,
      );
    }

    for (final Object? entry
        in (meta['indexes'] as List<dynamic>? ?? const <dynamic>[])) {
      final Map<String, dynamic> definition = entry as Map<String, dynamic>;
      await restored.createIndex(
        definition['collection'] as String,
        (definition['fields'] as List<dynamic>).cast<String>(),
      );
    }
    await restored.close();
    db = null;
    // Durable before the swap: it is what lets a crash midway be finished.
    final File marker = File(p.join(staging.path, _restoreCompleteMarker));
    final RandomAccessFile markerFile = await marker.open(mode: FileMode.write);
    try {
      await markerFile.flush();
    } finally {
      await markerFile.close();
    }
    syncDirectory(staging.path);
    await _installRestoredDatabase(staging, path, overwrite);
  } catch (_) {
    await db?.close();
    if (await staging.exists()) {
      await _retryWhileBusy(() => staging.delete(recursive: true));
    }
    rethrow;
  } finally {
    await handle.close();
  }
  return ReaxDB.open(
    path: requested,
    encryption: encryption,
    syncMode: syncMode,
    schemaVersion: schemaVersion,
  );
}
