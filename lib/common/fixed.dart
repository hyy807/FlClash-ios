import 'dart:math' show min;

import 'iterable.dart';

class FixedList<T> {
  final int maxLength;
  final List<T> _list;

  final int _revision;
  List<T>? _snapshot;

  FixedList(this.maxLength, {List<T>? list})
    : assert(maxLength > 0, 'FixedList without a cap grows without bound'),
      _list = (list ?? [])..truncate(maxLength),
      _revision = 0;

  FixedList._(this.maxLength, this._list, this._revision);

  int get revision => _revision;

  void add(T item) {
    _list.add(item);
    _list.truncate(maxLength);
    _snapshot = null;
  }

  void clear() {
    _list.clear();
    _snapshot = null;
  }

  FixedList<T> append(T item) {
    add(item);
    return FixedList._(maxLength, _list, _revision + 1);
  }

  FixedList<T> appendAll(
    Iterable<T> items, {
    bool Function(T)? retain,
    int reserve = 0,
  }) {
    items.forEach(_list.add);
    final overflow = _list.length - maxLength;
    if (overflow > 0 && retain != null && reserve > 0) {
      final slots = min(reserve, maxLength - 1);
      final end = overflow + slots;
      final matches = _list.take(end).where(retain).length;
      var keep = min(matches, slots);
      var ordinary = slots - keep;
      var write = end;
      // Compact backwards so retained entries stay in chronological order.
      for (var i = end - 1; i >= 0 && write > overflow; i--) {
        if (retain(_list[i]) ? keep-- > 0 : ordinary-- > 0) {
          _list[--write] = _list[i];
        }
      }
    }
    _list.truncate(maxLength);
    _snapshot = null;
    return FixedList._(maxLength, _list, _revision + 1);
  }

  FixedList<T> replace(Map<int, T> items) {
    items.forEach((index, item) => _list[index] = item);
    _snapshot = null;
    return FixedList._(maxLength, _list, _revision + 1);
  }

  List<T> get list => _snapshot ??= List.unmodifiable(_list);

  int get length => _list.length;

  T operator [](int index) => _list[index];

  FixedList<T> copyWith() {
    return FixedList(maxLength, list: List.of(_list));
  }

  @override
  bool operator ==(Object other) =>
      other is FixedList<T> &&
      identical(other._list, _list) &&
      other._revision == _revision;

  @override
  int get hashCode => Object.hash(identityHashCode(_list), _revision);
}

/// Restores the head that [latest] trimmed off [current] so a paused view
/// stays anchored; the result is capped at [limit] from the tail.
List<T> retainTrimmedHead<T>(
  List<T> current,
  List<T> latest,
  int limit, {
  Object Function(T item)? keyOf,
}) {
  if (current.isEmpty || latest.isEmpty) {
    return latest;
  }
  final first = latest.first;
  final index = keyOf == null
      ? current.indexWhere((item) => identical(item, first))
      : current.indexWhere((item) => keyOf(item) == keyOf(first));
  if (index == 0) {
    return latest;
  }
  final head = index > 0 ? current.sublist(0, index) : current;
  return List.unmodifiable([...head, ...latest].take(limit));
}
