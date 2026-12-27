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
  void operator []=(String key, dynamic value) => _mine[key] = value;

  @override
  dynamic remove(Object? key) =>
      _map.containsKey(key) ? _mine.remove(key) : null;

  @override
  void clear() {
    _map = <String, dynamic>{};
    _own = true;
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
  void forEach(void Function(String key, dynamic value) action) =>
      _readable.forEach(action);

  // Views, like those of any map: they show the changes made later.

  @override
  Iterable<String> get keys => _View<String>(() => _map.keys);

  @override
  Iterable<dynamic> get values => _View<dynamic>(() => _readable.values);

  @override
  Iterable<MapEntry<String, dynamic>> get entries =>
      _View<MapEntry<String, dynamic>>(() => _readable.entries);
}

final class _View<E> extends Iterable<E> {
  const _View(this._current);

  final Iterable<E> Function() _current;

  @override
  Iterator<E> get iterator => _current().iterator;

  @override
  int get length => _current().length;

  @override
  bool get isEmpty => _current().isEmpty;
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
  void addAll(Iterable<dynamic> iterable) => _mine.addAll(iterable);

  @override
  void insert(int index, dynamic element) => _mine.insert(index, element);

  @override
  void insertAll(int index, Iterable<dynamic> iterable) =>
      _mine.insertAll(index, iterable);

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
