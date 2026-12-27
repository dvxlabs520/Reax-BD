/// The decoded copy of every user entry, for `ReaxDB.open(keepInMemory:)`.
library;

import 'dart:collection';
import 'dart:typed_data';

import '../util/code_point_order.dart';
import '../util/value_codec.dart';

/// One entry: the user value and its optional expiry.
///
/// An entry made from a record envelope decodes it the first time its value
/// is read, then keeps the decoded value. Writes and opening therefore pay
/// no decoding; each value is decoded once, when it is first needed.
abstract interface class MemoryEntry {
  /// The key it is stored under.
  String get key;

  /// The decoded value, exactly as a read from disk would return it.
  Object? get value;

  /// Absolute expiry instant, or null when the entry never expires.
  DateTime? get expiresAt;

  /// Whether this entry is expired at [now].
  bool isExpiredAt(DateTime now);
}

/// The names of the fields of the documents decoded so far.
final Map<String, String> _names = <String, String>{};

/// More names than this, or longer ones, are not those of fields: they are
/// data, such as ids.
const int _maxNames = 1024;
const int _maxNameLength = 64;

/// [value] with field names that are the same objects in every document, not
/// new ones in each. It takes less memory, and a loop over many documents
/// finds a field faster when its name is always the same object.
Object? _withSharedNames(Object? value) {
  if (value is! Map<String, dynamic>) return value;
  final Map<String, dynamic> shared = <String, dynamic>{};
  value.forEach((String name, dynamic field) {
    String? known = _names[name];
    if (known == null) {
      if (_names.length < _maxNames && name.length <= _maxNameLength) {
        _names[name] = name;
      }
      known = name;
    }
    shared[known] = field;
  });
  return shared;
}

/// What the store holds for a key. Writing to the key again changes it, so a
/// walk goes from one entry to the next without looking keys up.
final class _Slot implements MemoryEntry {
  _Slot(this.key);

  @override
  final String key;

  Object? _value;

  /// The record [_value] is decoded from when it is needed.
  Uint8List? _envelope;

  @override
  DateTime? expiresAt;

  @override
  Object? get value => _envelope == null ? _value : _decode();

  Object? _decode() {
    _value = _withSharedNames(RecordEnvelope.decode(_envelope!).value);
    _envelope = null;
    return _value;
  }

  @override
  bool isExpiredAt(DateTime now) {
    final DateTime? at = expiresAt;
    return at != null && !now.isBefore(at);
  }
}

/// A slot as it was when a snapshot was taken.
final class _Snapshot implements MemoryEntry {
  _Snapshot(_Slot slot)
    : key = slot.key,
      _value = slot._value,
      _envelope = slot._envelope,
      _slot = slot,
      expiresAt = slot.expiresAt;

  @override
  final String key;

  @override
  final DateTime? expiresAt;

  final _Slot _slot;
  Object? _value;
  Uint8List? _envelope;

  @override
  Object? get value {
    final Uint8List? envelope = _envelope;
    if (envelope != null) {
      // Decoded for the slot too, unless it has changed since.
      _value = identical(_slot._envelope, envelope)
          ? _slot.value
          : RecordEnvelope.decode(envelope).value;
      _envelope = null;
    }
    return _value;
  }

  @override
  bool isExpiredAt(DateTime now) {
    final DateTime? at = expiresAt;
    return at != null && !now.isBefore(at);
  }
}

/// Every user entry of a database, decoded and kept in memory.
///
/// It mirrors the user key space of the storage engine exactly, expired
/// entries included until they are reclaimed, because the write pipeline
/// relies on it for the previous value of a key (index maintenance). Readers
/// check expiry themselves.
///
/// The decoded values are never changed: readers get them through
/// `shareValue`.
///
/// Keys are ordered like the storage engine orders their UTF-8 bytes (code
/// point order), so scans return the same order in both modes.
final class MemoryStore {
  final HashMap<String, _Slot> _slots = HashMap<String, _Slot>();
  // The same slots in key order, for scans.
  final _SortedSlots _ordered = _SortedSlots();

  /// Number of entries, expired ones included.
  int get length => _slots.length;

  /// The entry for [key], or null. It changes when the key is written again.
  MemoryEntry? operator [](String key) => _slots[key];

  /// Stores [value] under [key].
  void put(String key, Object? value, DateTime? expiresAt) => _slot(key)
    .._value = value
    .._envelope = null
    ..expiresAt = expiresAt;

  /// Stores the plaintext record [envelope] under [key], decoded on first
  /// read.
  void putEncoded(String key, Uint8List envelope, DateTime? expiresAt) =>
      _slot(key)
        .._value = null
        .._envelope = envelope
        ..expiresAt = expiresAt;

  _Slot _slot(String key) {
    final _Slot? slot = _slots[key];
    if (slot != null) return slot;
    final _Slot added = _Slot(key);
    _ordered.add(added);
    return _slots[key] = added;
  }

  /// Removes [key].
  void remove(String key) {
    if (_slots.remove(key) != null) _ordered.remove(key);
  }

  /// Removes every entry.
  void clear() {
    _slots.clear();
    _ordered.clear();
  }

  /// The entries with keys in `[start, end)` that are live at [now], in key
  /// order or reverse key order, at most [limit] of them.
  ///
  /// A null bound is unbounded. The result is a snapshot: writes made after
  /// this returns do not change it, the same as a scan of the storage engine.
  List<MemoryEntry> snapshot(
    String? start,
    String? end, {
    required DateTime now,
    bool reverse = false,
    int? limit,
  }) {
    final List<MemoryEntry> out = <MemoryEntry>[];
    if (limit != null && limit <= 0) return out;
    bool add(_Slot slot) {
      if (!slot.isExpiredAt(now)) out.add(_Snapshot(slot));
      return limit == null || out.length < limit;
    }

    if (!reverse) {
      _ordered.walkForward(start, end, add);
    } else {
      _ordered.walkBackward(start, end, add);
    }
    return out;
  }

  /// Calls [visit] with the live entries in `[start, end)`, in key order,
  /// until it returns false. Nothing may change the store meanwhile, so
  /// [visit] must not await, nor keep the entry.
  void walk(
    String? start,
    String? end,
    DateTime now,
    bool Function(MemoryEntry entry) visit,
  ) => _ordered.walkForward(
    start,
    end,
    (_Slot slot) => slot.isExpiredAt(now) || visit(slot),
  );

  /// The live entries in `[start, end)`, in key order or reverse key order.
  ///
  /// Not a snapshot: they are read from the store as they are gone through.
  /// Changing it meanwhile is allowed. Entries that were not reached yet are
  /// found as they are then, and none is found twice.
  Iterable<MemoryEntry> entries(
    String? start,
    String? end, {
    bool reverse = false,
  }) => _Entries(_ordered, start, end, reverse);

  /// How many entries have a key in `[start, end)`, expired ones included.
  /// Does not look at them one by one.
  int countBetween(String? start, String? end) =>
      _ordered.countBetween(start, end);

  /// Orders keys by code point, which is the order of their UTF-8 bytes.
  static int compareKeys(String a, String b) => compareCodePoints(a, b);

  /// The smallest string greater than every string that starts with
  /// [prefix], or null when there is none (the prefix is all U+10FFFF).
  static String? prefixUpperBound(String prefix) {
    final List<int> runes = prefix.runes.toList();
    while (runes.isNotEmpty) {
      final int last = runes.removeLast();
      if (last < 0x10FFFF) {
        // Skip the surrogate range, which holds no code points.
        runes.add(last + 1 == 0xD800 ? 0xE000 : last + 1);
        return String.fromCharCodes(runes);
      }
    }
    return null;
  }
}

/// Slots kept sorted by key with [MemoryStore.compareKeys], in chunks.
///
/// A chunk holds up to [_maxChunk] slots, so an insert or a removal shifts at
/// most that many elements, finding a position is two binary searches, and a
/// walk is a plain loop over arrays.
final class _SortedSlots {
  static const int _maxChunk = 1024;

  final List<List<_Slot>> _chunks = <List<_Slot>>[];

  /// Changes whenever positions do.
  int _version = 0;

  /// Inserts [slot], whose key must not be present.
  void add(_Slot slot) {
    _version++;
    if (_chunks.isEmpty) {
      _chunks.add(<_Slot>[slot]);
      return;
    }
    final List<_Slot> last = _chunks.last;
    // Keys often come in order: opening a database, dates, counters.
    final bool atTheEnd = MemoryStore.compareKeys(last.last.key, slot.key) < 0;
    final int c = atTheEnd ? _chunks.length - 1 : _chunkFor(slot.key);
    final List<_Slot> chunk = _chunks[c];
    if (atTheEnd) {
      if (chunk.length == _maxChunk) {
        _chunks.add(<_Slot>[slot]);
        return;
      }
      chunk.add(slot);
    } else {
      chunk.insert(_lowerBound(chunk, slot.key), slot);
    }
    if (chunk.length > _maxChunk) {
      final int half = chunk.length ~/ 2;
      _chunks.insert(c + 1, chunk.sublist(half));
      chunk.removeRange(half, chunk.length);
    }
  }

  /// Removes the slot of [key], which must be present.
  void remove(String key) {
    _version++;
    final int c = _chunkFor(key);
    final List<_Slot> chunk = _chunks[c];
    final int at = _lowerBound(chunk, key);
    if (at < chunk.length && chunk[at].key == key) chunk.removeAt(at);
    if (chunk.isEmpty) _chunks.removeAt(c);
  }

  void clear() {
    _version++;
    _chunks.clear();
  }

  /// Calls [visit] with the slots whose keys are in `[start, end)` in order,
  /// until it returns false. Null bounds are unbounded.
  void walkForward(String? start, String? end, bool Function(_Slot) visit) {
    if (_chunks.isEmpty) return;
    final (int first, int from) = start == null ? (0, 0) : _positionOf(start);
    final (int last, int to) = end == null
        ? (_chunks.length - 1, _chunks.last.length)
        : _positionOf(end);
    for (int c = first; c <= last; c++) {
      final List<_Slot> chunk = _chunks[c];
      final int stop = c == last ? to : chunk.length;
      for (int i = c == first ? from : 0; i < stop; i++) {
        if (!visit(chunk[i])) return;
      }
    }
  }

  /// Calls [visit] with the slots whose keys are in `[start, end)` in reverse
  /// order, until it returns false. Null bounds are unbounded.
  void walkBackward(String? start, String? end, bool Function(_Slot) visit) {
    if (_chunks.isEmpty) return;
    final (int first, int from) = start == null ? (0, 0) : _positionOf(start);
    final (int last, int to) = end == null
        ? (_chunks.length - 1, _chunks.last.length)
        : _positionOf(end);
    for (int c = last; c >= first; c--) {
      final List<_Slot> chunk = _chunks[c];
      final int stop = c == first ? from : 0;
      for (int i = (c == last ? to : chunk.length) - 1; i >= stop; i--) {
        if (!visit(chunk[i])) return;
      }
    }
  }

  /// How many slots have a key in `[start, end)`.
  int countBetween(String? start, String? end) {
    if (_chunks.isEmpty) return 0;
    final (int first, int from) = start == null ? (0, 0) : _positionOf(start);
    final (int last, int to) = end == null
        ? (_chunks.length - 1, _chunks.last.length)
        : _positionOf(end);
    int count = to - from;
    for (int c = first; c < last; c++) {
      count += _chunks[c].length;
    }
    return count < 0 || first > last ? 0 : count;
  }

  /// The chunk of the first slot whose key is not less than [key], and its
  /// index there, which is the length of the chunk when it would come right
  /// after it.
  (int, int) _positionOf(String key) {
    final int c = _chunkFor(key);
    return (c, _lowerBound(_chunks[c], key));
  }

  /// The chunk [key] belongs in: the last one whose first key is not
  /// greater than [key], or the first chunk.
  int _chunkFor(String key) {
    int low = 0;
    int high = _chunks.length - 1;
    while (low < high) {
      final int mid = (low + high + 1) >> 1;
      if (MemoryStore.compareKeys(_chunks[mid].first.key, key) <= 0) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return low;
  }

  /// The first index in [chunk] whose key is not less than [key].
  static int _lowerBound(List<_Slot> chunk, String key) {
    int low = 0;
    int high = chunk.length;
    while (low < high) {
      final int mid = (low + high) >> 1;
      if (MemoryStore.compareKeys(chunk[mid].key, key) < 0) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low;
  }
}

/// The result of [MemoryStore.entries].
final class _Entries extends Iterable<MemoryEntry> {
  const _Entries(this._slots, this._start, this._end, this._reverse);

  final _SortedSlots _slots;
  final String? _start;
  final String? _end;
  final bool _reverse;

  @override
  Iterator<MemoryEntry> get iterator => _reverse
      ? _BackwardIterator(_slots, _start, _end)
      : _ForwardIterator(_slots, _start, _end);
}

/// Goes through slots in key order.
final class _ForwardIterator implements Iterator<MemoryEntry> {
  _ForwardIterator(this._slots, this._start, this._end) {
    _find(_start);
  }

  final _SortedSlots _slots;
  final String? _start;
  final String? _end;

  /// The version of [_slots] the positions below are for.
  int _version = 0;
  int _chunk = 0;
  int _lastChunk = -1;
  int _lastStop = 0;

  /// The slots of [_chunk], and which of them are left.
  List<_Slot> _in = const <_Slot>[];
  int _next = 0;
  int _stop = 0;

  _Slot? _current;

  @override
  MemoryEntry get current => _current!;

  void _find(String? from) {
    _version = _slots._version;
    final List<List<_Slot>> chunks = _slots._chunks;
    _next = _stop = 0;
    _lastChunk = -1;
    _chunk = 0;
    if (chunks.isEmpty) return;
    final String? end = _end;
    final (int lastChunk, int lastStop) = end == null
        ? (chunks.length - 1, chunks.last.length)
        : _slots._positionOf(end);
    final (int chunk, int next) = from == null
        ? (0, 0)
        : _slots._positionOf(from);
    _lastChunk = lastChunk;
    _lastStop = lastStop;
    _chunk = chunk;
    _next = next;
    _enter();
  }

  void _enter() {
    if (_chunk > _lastChunk) return;
    _in = _slots._chunks[_chunk];
    _stop = _chunk == _lastChunk ? _lastStop : _in.length;
  }

  @override
  bool moveNext() {
    if (_version != _slots._version) {
      final String? last = _current?.key;
      _find(last ?? _start);
      if (last != null && _next < _stop && _in[_next].key == last) _next++;
    }
    while (true) {
      while (_next < _stop) {
        final _Slot slot = _in[_next++];
        if (slot.expiresAt != null && slot.isExpiredAt(DateTime.now())) {
          continue;
        }
        _current = slot;
        return true;
      }
      if (_chunk >= _lastChunk) return false;
      _chunk++;
      _next = 0;
      _enter();
    }
  }
}

/// Goes through slots in reverse key order.
final class _BackwardIterator implements Iterator<MemoryEntry> {
  _BackwardIterator(this._slots, this._start, this._end) {
    _find(_end);
  }

  final _SortedSlots _slots;
  final String? _start;
  final String? _end;

  /// The version of [_slots] the positions below are for.
  int _version = 0;
  int _chunk = -1;
  int _firstChunk = 0;
  int _firstStop = 0;

  /// The slots of [_chunk], and which of them are left.
  List<_Slot> _in = const <_Slot>[];
  int _next = -1;
  int _stop = 0;

  _Slot? _current;

  @override
  MemoryEntry get current => _current!;

  /// Goes to the last slot before [until].
  void _find(String? until) {
    _version = _slots._version;
    final List<List<_Slot>> chunks = _slots._chunks;
    _next = _chunk = -1;
    _firstChunk = _stop = 0;
    if (chunks.isEmpty) return;
    final String? start = _start;
    final (int firstChunk, int firstStop) = start == null
        ? (0, 0)
        : _slots._positionOf(start);
    _firstChunk = firstChunk;
    _firstStop = firstStop;
    final (int chunk, int index) = until == null
        ? (chunks.length - 1, chunks.last.length)
        : _slots._positionOf(until);
    _chunk = chunk;
    _enter();
    _next = index - 1;
  }

  void _enter() {
    if (_chunk < _firstChunk) return;
    _in = _slots._chunks[_chunk];
    _next = _in.length - 1;
    _stop = _chunk == _firstChunk ? _firstStop : 0;
  }

  @override
  bool moveNext() {
    if (_version != _slots._version) _find(_current?.key ?? _end);
    while (true) {
      while (_chunk >= _firstChunk && _next >= _stop) {
        final _Slot slot = _in[_next--];
        if (slot.expiresAt != null && slot.isExpiredAt(DateTime.now())) {
          continue;
        }
        _current = slot;
        return true;
      }
      if (_chunk <= _firstChunk) return false;
      _chunk--;
      _enter();
    }
  }
}
