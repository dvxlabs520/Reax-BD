/// UTF-8 helpers that never change a string.
library;

import 'dart:convert';

/// Decodes [bytes] exactly.
///
/// `utf8.decode` drops a leading U+FEFF, taking it for a byte order mark.
/// In a key that made two different keys the same one after a restore, and
/// in a value it lost a character.
String decodeUtf8(List<int> bytes) {
  final String text = utf8.decode(bytes);
  final bool hasMark =
      bytes.length >= 3 &&
      bytes[0] == 0xEF &&
      bytes[1] == 0xBB &&
      bytes[2] == 0xBF;
  return hasMark ? '\uFEFF$text' : text;
}

/// Whether [text] holds half of a surrogate pair, which UTF-8 cannot
/// represent (`utf8.encode` replaces it with U+FFFD).
bool hasLoneSurrogate(String text) {
  for (int i = 0; i < text.length; i++) {
    final int unit = text.codeUnitAt(i);
    if (unit & 0xF800 != 0xD800) continue;
    if (unit >= 0xDC00 || i + 1 == text.length) return true;
    if (text.codeUnitAt(i + 1) & 0xFC00 != 0xDC00) return true;
    i++;
  }
  return false;
}
