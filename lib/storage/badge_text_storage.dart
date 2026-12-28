import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:badgemagic/others/byte_array_utils.dart';
import 'package:badgemagic/others/file_storage.dart';

/// A utility class to store and retrieve the original text of badges
class BadgeTextStorage {
  static Future<void> _pending = Future.value();

  /// Save the original text for a badge
  static Future<void> saveOriginalText(
      String badgeFilename, String originalText) {
    return _update((texts) {
      texts[badgeFilename] = originalText;
      return true;
    });
  }

  /// Get the original text for a badge
  static Future<String> getOriginalText(String badgeFilename) async {
    try {
      final textStorage = await _getTextStorage();
      return textStorage[badgeFilename] ?? '';
    } catch (e) {
      logger.e('Error getting original text: $e');
      return '';
    }
  }

  /// Move the original text mapping from oldFilename to newFilename
  static Future<void> moveOriginalText(String oldFilename, String newFilename) {
    return _update((texts) {
      final text = texts.remove(oldFilename);
      if (text == null) return false;
      texts[newFilename] = text;
      return true;
    });
  }

  /// Delete the original text for a badge
  static Future<void> deleteOriginalText(String badgeFilename) {
    return _update((texts) => texts.remove(badgeFilename) != null);
  }

  static Future<Map<String, String>> _getTextStorage() async {
    final file =
        File(await FileStorage.filePath(FileStorage.badgeTextFilename));
    if (!await file.exists()) return {};

    // A read error must not turn the next save into an empty replacement.
    final content = await file.readAsString();
    if (content.isEmpty) return {};
    return Map<String, String>.from(jsonDecode(content) as Map);
  }

  // All badges share one file. Serialize the entire read-modify-write operation.
  static Future<void> _update(bool Function(Map<String, String>) change) async {
    final previous = _pending;
    final done = Completer<void>();
    _pending = done.future;
    await previous;
    try {
      final texts = await _getTextStorage();
      if (change(texts)) {
        await FileStorage.write(
            FileStorage.badgeTextFilename, jsonEncode(texts),
            overwrite: true);
      }
    } finally {
      done.complete();
    }
  }
}
