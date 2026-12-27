/// Values shared with a caller, copied only if the caller changes them.
library;

import 'dart:collection';
import 'dart:typed_data';

/// [value], which nothing changes any more, as something a caller may change
/// without changing [value].
///
/// The result behaves like a deep copy and costs almost nothing: maps and
/// lists read from [value] itself until the caller changes one of them, or
/// takes a map or list out of it.
///
/// Expects the types a decode produces: `Map<String, dynamic>`,
/// `List<dynamic>` and [Uint8List]. Everything else is immutable.
Object? shareValue(Object? value) {
  if (value is String) return value;
  if (value is Map<String, dynamic>) return CopyOnWriteMap(value);
  if (value is Uint8List) return Uint8List.fromList(value);
  if (value is List) return CopyOnWriteList(value);
  return value;
}

/// [value] with the ordinary maps and lists of the SDK, all of them new, in
/// place of the ones made by [shareValue].
Object? plainCopy(Object? value) => switch (value) {
  final Map<String, dynamic> map => <String, dynamic>{
    for (final MapEntry<String, dynamic> entry in map.entries)
      entry.key: plainCopy(entry.value),
  },
  Uint8List() => value,
  final List<dynamic> list => <dynamic>[
    for (final Object? element in list) plainCopy(element),
  ],
  _ => value,
};

/// Whether [shareValue] returns [value] itself.
bool _isPlain(Object? value) =>
    value is String || value is num || (value is! Map && value is! List);

/// A copy of a map that is made when it is needed.
final class CopyOnWriteMap extends MapBase<String, dynamic> {
  /// A map with the entries of [shared], which nobody may change from now
  /// on.
  CopyOnWriteMap(Map<String, dynamic> shared) : _map = shared;

  /// The shared map, or this map's own one once [_own].
  Map<String, dynamic> _map;
  bool _own = false;

  /// Counts the keys added and removed, which a loop over this map must not
  /// do: like that of any map, it then ends with an error.
  int _changes = 0;

  /// Whether every value of the shared map can be handed out as it is.
  bool? _plain;

  /// This map's own entries, which may be changed.
  Map<String, dynamic> get _mine {
    if (!_own) {
      _map = <String, dynamic>{
        for (final MapEntry<String, dynamic> entry in _map.entries)
          entry.key: shareValue(entry.value),
      };
      _own = true;
    }
    return _map;
  }

  /// Entries whose values can all be handed out.
  Map<String, dynamic> get _readable =>
      _own || (_plain ??= _map.values.every(_isPlain)) ? _map : _mine;

  @override
  dynamic operator [](Object? key) {
    final Object? value = _map[key];
    // A map or list is copied before it is handed out, and the copy is
    // kept: asking twice returns the same object, changes included.
    return _own || _isPlain(value) ? value : _mine[key];
  }

  @override
  void operator []=(String key, dynamic value) {
    final Map<String, dynamic> mine = _mine;
    final int length = mine.length;
    mine[key] = value;
    if (mine.length != length) _changes++;
  }

  @override
  dynamic remove(Object? key) {
    if (!_map.containsKey(key)) return null;
    _changes++;
    return _mine.remove(key);
  }

  /// By the map itself. It removes each entry before it asks about the next
  /// one, or all of them at the end when compiled for the web, so what counts
  /// as a change is what is gone.
  @override
  void removeWhere(bool Function(String key, dynamic value) test) {
    final Map<String, dynamic> mine = _mine;
    int length = mine.length;
    void count() {
      if (mine.length != length) _changes++;
    }

    try {
      mine.removeWhere((String key, dynamic value) {
        count();
        try {
          return test(key, value);
        } finally {
          length = mine.length;
        }
      });
    } finally {
      count();
    }
  }

  @override
  void clear() {
    if (_map.isEmpty) return;
    _changes++;
    if (_own) {
      _map.clear();
    } else {
      _map = <String, dynamic>{};
      _own = true;
    }
  }

  @override
  bool containsKey(Object? key) => _map.containsKey(key);

  @override
  int get length => _map.length;

  @override
  bool get isEmpty => _map.isEmpty;

  @override
  bool get isNotEmpty => _map.isNotEmpty;

  @override
  void forEach(void Function(String key, dynamic value) action) {
    final Map<String, dynamic> readable = _readable;
    if (_own) return readable.forEach(action);
    final int changes = _changes;
    readable.forEach((String key, dynamic value) {
      action(key, _own ? _map[key] : value);
      if (_changes != changes) throw ConcurrentModificationError(this);
    });
  }

  // Views, like those of any map: they show the changes made later.

  @override
  Iterable<String> get keys => _Keys(this);

  @override
  Iterable<dynamic> get values => _Values(this);

  @override
  Iterable<MapEntry<String, dynamic>> get entries => _Entries(this);
}

/// What [CopyOnWriteMap.keys], `values` and `entries` have in common.
abstract base class _View<E> extends Iterable<E> {
  const _View(this._of);

  final CopyOnWriteMap _of;

  @override
  int get length => _of.length;

  @override
  bool get isEmpty => _of.isEmpty;
}

final class _Keys extends _View<String> {
  const _Keys(super._of);

  @override
  Iterator<String> get iterator => _of._own
      ? _of._map.keys.iterator
      : _SharedIterator<String, String>(
          _of,
          _of._map.keys.iterator,
          (String key) => key,
        );

  @override
  bool contains(Object? element) => _of.containsKey(element);
}

final class _Values extends _View<dynamic> {
  const _Values(super._of);

  @override
  Iterator<dynamic> get iterator {
    final Map<String, dynamic> readable = _of._readable;
    if (_of._own) return readable.values.iterator;
    return _SharedIterator<MapEntry<String, dynamic>, dynamic>(
      _of,
      readable.entries.iterator,
      (MapEntry<String, dynamic> entry) =>
          _of._own ? _of._map[entry.key] : entry.value,
    );
  }
}

final class _Entries extends _View<MapEntry<String, dynamic>> {
  const _Entries(super._of);

  @override
  Iterator<MapEntry<String, dynamic>> get iterator {
    final Map<String, dynamic> readable = _of._readable;
    if (_of._own) return readable.entries.iterator;
    return _SharedIterator<
      MapEntry<String, dynamic>,
      MapEntry<String, dynamic>
    >(
      _of,
      readable.entries.iterator,
      (MapEntry<String, dynamic> entry) => _of._own
          ? MapEntry<String, dynamic>(entry.key, _of._map[entry.key])
          : entry,
    );
  }
}

/// Goes through the shared entries of a map that may get its own ones on the
/// way, and behaves as if it always had them: a value changed meanwhile is
/// found changed, and adding or removing a key is an error.
final class _SharedIterator<S, E> implements Iterator<E> {
  _SharedIterator(this._of, this._shared, this._element)
    : _changes = _of._changes;

  final CopyOnWriteMap _of;
  final Iterator<S> _shared;
  final E Function(S shared) _element;
  final int _changes;
  E? _current;

  @override
  E get current => _current as E;

  @override
  bool moveNext() {
    if (_of._changes != _changes) throw ConcurrentModificationError(_of);
    if (_shared.moveNext()) {
      _current = _element(_shared.current);
      return true;
    }
    _current = null;
    return false;
  }
}

/// A copy of a list that is made when it is needed.
final class CopyOnWriteList extends ListBase<dynamic> {
  /// A list with the elements of [shared], which nobody may change from now
  /// on.
  CopyOnWriteList(List<dynamic> shared) : _list = shared;

  /// The shared list, or this list's own one once [_own].
  List<dynamic> _list;
  bool _own = false;

  /// This list's own elements, which may be changed.
  List<dynamic> get _mine {
    if (!_own) {
      _list = <dynamic>[
        for (final Object? element in _list) shareValue(element),
      ];
      _own = true;
    }
    return _list;
  }

  @override
  int get length => _list.length;

  @override
  set length(int length) => _mine.length = length;

  @override
  dynamic operator [](int index) {
    final Object? value = _list[index];
    return _own || _isPlain(value) ? value : _mine[index];
  }

  @override
  void operator []=(int index, dynamic value) => _mine[index] = value;

  @override
  void add(dynamic element) => _mine.add(element);

  @override
  void addAll(Iterable<dynamic> iterable) =>
      _mine.addAll(identical(iterable, this) ? _mine : iterable);

  @override
  void insert(int index, dynamic element) => _mine.insert(index, element);

  @override
  void insertAll(int index, Iterable<dynamic> iterable) =>
      _mine.insertAll(index, identical(iterable, this) ? _mine : iterable);

  @override
  void setAll(int index, Iterable<dynamic> iterable) =>
      _mine.setAll(index, identical(iterable, this) ? _mine : iterable);

  @override
  dynamic removeAt(int index) => _mine.removeAt(index);

  @override
  dynamic removeLast() => _mine.removeLast();

  @override
  void removeRange(int start, int end) => _mine.removeRange(start, end);

  @override
  void sort([int Function(dynamic a, dynamic b)? compare]) =>
      _mine.sort(compare);
}
