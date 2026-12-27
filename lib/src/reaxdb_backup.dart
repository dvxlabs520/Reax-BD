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

  final Sink<List<int>> _sink;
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

  /// Writes the trailing digest.
  void finish() {
    _drain();
    _hash.close();
    _sink.add(_digest.value!.bytes);
  }
}

/// Buffered reader over an archive.
final class _ArchiveReader {
  _ArchiveReader(this._file, this._path, this._end);

  final ArchiveSource _file;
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
  Archive archive,
  EncryptionConfig encryption,
) async {
  final Uint8List? salt = encryption is Aes256PassphraseConfig
      ? KeyDerivation.generateSalt()
      : null;
  final EncryptionEngine? cipher = await _archiveEngine(encryption, salt);

  int entries = 0;
  await archive.write((Sink<List<int>> sink) async {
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
            // Whether the values are unique is not known until a unique
            // index is complete, and restoring does not check it again.
            for (final IndexDefinition d in db._indexes.listIndexes())
              if (!d.unique || db._indexes.isComplete(d))
                <String, dynamic>{
                  'collection': d.collection,
                  'fields': d.fields,
                  if (d.unique) 'unique': true,
                },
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
    out.finish();
  });
  await db._logger.info('Exported $entries entries to ${archive.path}');
  return entries;
}

/// Verifies the trailing SHA-256 of [archive] by streaming it.
Future<void> _verifyArchiveDigest(Archive archive, int version) async {
  if (version == 1) return _verifyVersion1Digest(archive);
  final _DigestSink digest = _DigestSink();
  final ByteConversionSink hash = sha256.startChunkedConversion(digest);
  final ArchiveSource handle = await archive.open();
  try {
    int offset = 0;
    final int bodyEnd = handle.length - 32;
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
    await _checkTrailer(handle, bodyEnd, digest.value!, archive.path);
  } finally {
    await handle.close();
  }
}

/// ReaxDB 2.0 hashed only the metadata and the body, not the header or the
/// lengths in front of them.
Future<void> _verifyVersion1Digest(Archive archive) async {
  final _DigestSink digest = _DigestSink();
  final ByteConversionSink hash = sha256.startChunkedConversion(digest);
  final ArchiveSource handle = await archive.open();
  try {
    final int bodyEnd = handle.length - 32;
    final _ArchiveReader reader = _ArchiveReader(handle, archive.path, bodyEnd);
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
        path: archive.path,
        offset: reader.position,
      );
    }
    await _checkTrailer(handle, bodyEnd, digest.value!, archive.path);
  } finally {
    await handle.close();
  }
}

/// Throws unless the 32 bytes of [handle] at [offset] are [digest].
Future<void> _checkTrailer(
  ArchiveSource handle,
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

Future<ReaxDB> _importArchive({
  required Archive archive,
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
  path = await databaseHost.resolveRestoreTarget(requested);
  final String archivePath = archive.path;
  final int length;
  final int magic;
  final int version;
  final ArchiveSource probe = await archive.open();
  try {
    length = probe.length;
    if (length < 6 + 32) {
      throw CorruptionException(
        'Archive is too small to be a ReaxDB export',
        path: archivePath,
      );
    }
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
  await _verifyArchiveDigest(archive, version);
  await databaseHost.checkRestoreTarget(path, overwrite: overwrite);

  // Restore into a sibling staging directory and move it into place only
  // once complete: a failure or a crash midway never leaves a half-restored
  // database at [path].
  final String staging = databaseHost.createStaging(path);
  final ArchiveSource handle = await archive.open();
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
      path: staging,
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
      await restored._recreateIndex(
        definition['collection'] as String,
        (definition['fields'] as List<dynamic>).cast<String>(),
        unique: definition['unique'] == true,
      );
    }
    await restored.close();
    db = null;
    await databaseHost.installStaging(staging, path, overwrite: overwrite);
  } catch (_) {
    await db?.close();
    await databaseHost.discardStaging(staging);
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
