/// String comparison in code point order.
library;

import 'dart:convert';

import 'utf8.dart';

/// Compares [a] and [b] by code point, which is the order of their UTF-8
/// bytes, and so the order the storage engine and the index encoding use.
///
/// Plain `String.compareTo` compares UTF-16 code units, which puts
/// characters above U+FFFF (stored as surrogate pairs) before U+E000 to
/// U+FFFF. Remapping both ranges when two units differ fixes that.
int compareCodePoints(String a, String b) {
  final int length = a.length < b.length ? a.length : b.length;
  for (int i = 0; i < length; i++) {
    int x = a.codeUnitAt(i);
    int y = b.codeUnitAt(i);
    if (x == y) continue;
    if (x >= 0xD800 && y >= 0xD800) {
      x = x >= 0xE000 ? x - 0x800 : x + 0x2000;
      y = y >= 0xE000 ? y - 0x800 : y + 0x2000;
    }
    return x - y;
  }
  return a.length - b.length;
}

/// [compareCodePoints] for strings that may hold half of a surrogate pair.
///
/// UTF-8 replaces it with U+FFFD, so that is its place in the encoding of an
/// index, and in this order too. Strings that differ only in what was
/// replaced still are different: those are compared as they are.
int compareEncodedOrder(String a, String b) {
  if (hasLoneSurrogate(a) || hasLoneSurrogate(b)) {
    final int encoded = compareCodePoints(_wellFormed(a), _wellFormed(b));
    if (encoded != 0) return encoded;
  }
  return compareCodePoints(a, b);
}

String _wellFormed(String text) =>
    utf8.decode(utf8.encode('.$text')).substring(1);
