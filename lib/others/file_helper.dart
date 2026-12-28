import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:badgemagic/models/data.dart';
import 'package:badgemagic/storage/badge_text_storage.dart';
import 'package:badgemagic/others/byte_array_utils.dart';
import 'package:badgemagic/others/clipart_image_processor.dart';
import 'package:badgemagic/others/data_to_bytearray_converter.dart';
import 'package:badgemagic/others/file_storage.dart';
import 'package:badgemagic/others/image_utils.dart';
import 'package:badgemagic/others/toast_utils.dart';
import 'package:badgemagic/providers/inline_image_provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:get_it/get_it.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

class FileHelper {
  static const _customCliparts = 'customCliparts';

  final InlineImageProvider imageCacheProvider =
      GetIt.instance<InlineImageProvider>();
  ImageUtils imageUtils = ImageUtils();

  void addToCache(Uint8List imageData, String filename) {
    // Inline messages refer to the index in this key, so keep it on edits.
    final existing = imageCacheProvider.clipartKey(filename);
    if (existing != null) {
      imageCacheProvider.imageCache[existing] = imageData;
      imageCacheProvider.notify();
      return;
    }
    _cacheInlineImage(imageData, filename);
  }

  int _cacheInlineImage(Uint8List imageData, Object source) {
    int key;
    if (imageCacheProvider.availableKeys.isNotEmpty) {
      key = imageCacheProvider.availableKeys.first;
      imageCacheProvider.availableKeys.remove(key);
    } else {
      key = imageCacheProvider.imageCache.length;
      while (imageCacheProvider.imageKeyForIndex(key) != null) {
        key++;
      }
    }

    imageCacheProvider.imageCache[[source, key]] = imageData;
    imageCacheProvider.notify();
    return key;
  }

  static List<List<int>>? _parseClipart(dynamic data) {
    if (data is! List || data.isEmpty) return null;
    final rows = data.map((row) => List<int>.from(row as List)).toList();
    final width = rows.first.length;
    if (width == 0 || rows.any((row) => row.length != width)) return null;
    return rows;
  }

  Future<void> generateClipartCache() async {
    imageCacheProvider.clipartsCache = {};
    final directory = await getApplicationDocumentsDirectory();
    final List<FileSystemEntity> files = directory.listSync();
    for (final file in files) {
      if (file is! File || !file.path.endsWith('.json')) continue;
      try {
        final rows = _parseClipart(jsonDecode(await file.readAsString()));
        if (rows == null) continue;
        imageCacheProvider.clipartsCache[file.uri.pathSegments.last] = rows;
      } catch (e) {
        logger.i('Error loading clipart ${file.path}: $e');
      }
    }
  }

  void removeFromCache(int key) {
    if (imageCacheProvider.imageCache.containsKey(key)) {
      imageCacheProvider.imageCache.remove(key);
      imageCacheProvider.availableKeys.add(key);
    }
  }

  Future<void> _addImageDataToCache(
      List<List<int>> imageData, String filename) async {
    final imageBytes = await imageUtils.convert2DListToUint8List(imageData);
    imageCacheProvider.clipartsCache[filename] = imageData;
    addToCache(imageBytes, filename);
  }

  Future<bool> updateClipart(String filename, List<List<int>> image) async {
    final List<List<int>> trimmed =
        ClipartImageProcessor.trimEmptyPadding(image);
    if (trimmed.isEmpty) {
      logger.i('Skipping save: clipart is empty after trimming');
      return false;
    }

    if (_parseClipart(await readFromFile(filename)) == null) return false;
    await FileStorage.write(filename, jsonEncode(trimmed), overwrite: true);
    await _addImageDataToCache(trimmed, filename);
    return true;
  }

  Future<void> loadImageCacheFromFiles() async {
    await generateClipartCache();
    await getBadgeDataFiles();
    final directory = await getApplicationDocumentsDirectory();
    // Legacy text stores positional IDs. Append symbols restored from badges
    // after the existing library, just as we do when first importing them.
    final modified = <String, DateTime>{};
    final restored = <String>[];
    for (final name in imageCacheProvider.clipartsCache.keys) {
      if (name.startsWith(FileStorage.badgeClipartPrefix)) {
        restored.add(name);
      } else {
        modified[name] = File('${directory.path}/$name').lastModifiedSync();
      }
    }
    final local = modified.keys.toList()
      ..sort((a, b) => modified[b]!.compareTo(modified[a]!));
    restored.sort();
    for (final name in local.followedBy(restored)) {
      final image = imageCacheProvider.clipartsCache[name];
      if (image != null) await _addImageDataToCache(image, name);
    }
  }

  Future<bool> saveImage(List<List<bool>> imageData) async {
    List<List<int>> image = List.generate(
        imageData.length, (i) => List<int>.filled(imageData[i].length, 0));

    for (int i = 0; i < imageData.length; i++) {
      for (int j = 0; j < imageData[i].length; j++) {
        image[i][j] = imageData[i][j] ? 1 : 0;
      }
    }

    final List<List<int>> trimmed =
        ClipartImageProcessor.trimEmptyPadding(image);
    if (trimmed.isEmpty) {
      logger.i('Skipping save: clipart is empty');
      return false;
    }

    String filename = FileStorage.generateUniqueFilename();

    logger.d('Saving image to file: $filename');

    String jsonData = jsonEncode(trimmed);

    logger.d('JSON data: $jsonData');

    await FileStorage.write(filename, jsonData);

    logger.d('Image saved to file: $filename');

    await _addImageDataToCache(trimmed, filename);
    return true;
  }

  Future<dynamic> readFromFile(String filename) async {
    try {
      final path = await FileStorage.filePath(filename);
      final file = File(path);
      if (await file.exists()) {
        final content = await file.readAsString();
        return jsonDecode(content);
      } else {
        logger.i('File not found: $path');
        return null;
      }
    } catch (e) {
      logger.i('Error reading from file: $e');
      return null;
    }
  }

  Future<void> updateBadgeText(String filename, List<String> newText) async {
    final file = File(await FileStorage.filePath(filename));
    final Map<String, dynamic> data = jsonDecode(await file.readAsString());
    data['messages'][0]['text'] = newText;
    _validateBadge(data);
    await FileStorage.write(filename, jsonEncode(data), overwrite: true);
    await getBadgeDataFiles();
  }

  static void _validateBadge(Map<String, dynamic> json) {
    final data = Data.fromJson(json);
    if (data.messages.length > DataToByteArrayConverter.maxMessages) {
      throw const FormatException('Too many badge messages');
    }
    for (final message in data.messages) {
      final hex = message.text.join();
      if (hex.length.isOdd || !isValidHex(hex)) {
        throw const FormatException('Invalid badge message');
      }
    }
  }

  Map<String, List<List<int>>> _usedCliparts(String text) {
    final used = <String, List<List<int>>>{};
    for (final match
        in InlineImageProvider.placeholderPattern.allMatches(text)) {
      final index = int.tryParse(match[1]!);
      if (index == null) continue;
      final key = imageCacheProvider.imageKeyForIndex(index);
      if (key is! List) continue; // Built-in symbols already ship with the app.
      final pixels = imageCacheProvider.clipartPixels(key);
      if (pixels != null) used[match[0]!] = pixels;
    }
    return used;
  }

  // IDs depend on cache order. Resolve the saved pixels on each edit without
  // changing the portable badge or rewriting any files.
  Future<String> editableBadgeText(
      String? filename, Map<String, dynamic> badge) async {
    final text = await BadgeTextStorage.getOriginalText(filename, badge: badge);
    // Only the local sidecar can refer directly to personal library IDs.
    if (badge[BadgeTextStorage.originalTextKey] != text ||
        !text.contains('<<')) {
      return text;
    }
    final embedded = _embeddedCliparts(badge);
    final local = <String, int>{
      if (embedded.isNotEmpty)
        for (final key in imageCacheProvider.imageCache.keys.whereType<List>())
          jsonEncode(imageCacheProvider.clipartPixels(key)): key[1],
    };
    final replacements = <String, String>{};
    for (final entry in embedded.entries) {
      final content = jsonEncode(entry.value);
      var index = local[content];
      if (index == null) {
        // Editing a badge must not recreate or overwrite a library file.
        final bytes = await imageUtils.convert2DListToUint8List(entry.value);
        index = _cacheInlineImage(bytes, entry.value);
        local[content] = index;
      }
      replacements[entry.key] = InlineImageProvider.placeholderFor(index);
    }
    return text.replaceAllMapped(InlineImageProvider.placeholderPattern,
        (match) {
      final token = match[0]!;
      final resolved = replacements[token];
      if (resolved != null) return resolved;
      // Only built-ins have integer keys. An unknown ID must never bind to
      // unrelated local pixels when this badge is edited and shared again.
      final index = int.tryParse(match[1]!);
      return imageCacheProvider.imageCache.containsKey(index) ? token : '?';
    });
  }

  Future<void> saveBadgeData(Data data, String filename, bool invert,
      {bool overwrite = false, String? originalText}) async {
    if (!FileStorage.isValidBadgeName(filename)) {
      throw const FormatException('Invalid badge name');
    }
    final jsonData = data.toJson();
    if (originalText != null && originalText.trim().isNotEmpty) {
      jsonData[BadgeTextStorage.originalTextKey] = originalText;
      final cliparts = _usedCliparts(originalText);
      if (cliparts.isNotEmpty) jsonData[_customCliparts] = cliparts;
    }

    final target = '$filename.json';
    String? previous;
    if (overwrite) {
      previous = await File(await FileStorage.filePath(target)).readAsString();
      // A matching filename could also belong to clipart or unrelated JSON.
      final existing = jsonDecode(previous) as Map<String, dynamic>;
      final oldBadge = Data.fromJson(existing);
      // The editor only loads the first slot. Preserve the other slots,
      // including fields outside the Message model.
      if (data.messages.length == 1 && oldBadge.messages.length > 1) {
        final messages = existing['messages'] as List;
        messages[0] = jsonData['messages'][0];
        jsonData['messages'] = messages;
      }
    } else if (await FileStorage.matchingBadgeName(filename) != null) {
      throw FileSystemException('Badge already exists', target);
    }

    _validateBadge(jsonData);
    jsonData['messages'][0]['invert'] = invert;
    final file = await FileStorage.write(target, jsonEncode(jsonData),
        overwrite: overwrite);
    if (originalText != null) {
      try {
        await BadgeTextStorage.saveOriginalText(target, originalText);
      } catch (_) {
        // Keep the badge and its original text together if the second write fails.
        if (previous == null) {
          await file.delete();
        } else {
          await FileStorage.write(target, previous, overwrite: true);
        }
        rethrow;
      }
    }
    _updateSavedBadgeCache(filename, jsonData);
  }

  void _updateSavedBadgeCache(String filename, Map<String, dynamic> jsonData) {
    final cacheKey = "$filename.json";
    final cache = imageCacheProvider.savedBadgeCache;
    final existingIndex = cache.indexWhere((entry) => entry.key == cacheKey);
    if (existingIndex >= 0) {
      logger.i('Updating existing badge in cache: $cacheKey');
      cache[existingIndex] = MapEntry(cacheKey, jsonData);
    } else {
      logger.i('Adding new badge to cache: $cacheKey');
      cache.add(MapEntry(cacheKey, jsonData));
    }
    imageCacheProvider.notify();
  }

  Future<void> getBadgeDataFiles() =>
      imageCacheProvider.reloadSavedBadgeCache();

  static Future<List<MapEntry<String, Map<String, dynamic>>>>
      readBadgeFiles() async {
    final directory = await getApplicationDocumentsDirectory();
    final List<FileSystemEntity> files = directory.listSync();
    final badgeDataList = <MapEntry<String, Map<String, dynamic>>>[];

    for (final file in files) {
      if (file is! File || !file.path.endsWith('.json')) continue;
      try {
        final data = jsonDecode(await file.readAsString());
        if (data is Map<String, dynamic> && data['messages'] is List) {
          // Validate what the badge card will read, but retain extra fields like invert.
          Data.fromJson(data);
          badgeDataList.add(MapEntry(file.uri.pathSegments.last, data));
        }
      } catch (e) {
        logger.i('Error parsing file ${file.path}: $e');
      }
    }
    return badgeDataList;
  }

  Data jsonToData(Map<String, dynamic> jsonData) {
    try {
      Data data = Data.fromJson(jsonData);
      return data;
    } catch (e) {
      if (e.toString().contains("Missing \"messages\" key")) {
        logger.w('Fixing missing "messages" key in badge data');

        Map<String, dynamic> fixedJsonData =
            Map<String, dynamic>.from(jsonData);
        fixedJsonData['messages'] = [
          {
            'text': jsonData['text'] ?? ['00'],
            'flash': jsonData['flash'] ?? false,
            'marquee': jsonData['marquee'] ?? false,
            'speed': jsonData['speed'] ?? '0x70',
            'mode': jsonData['mode'] ?? '0x00',
            'invert': jsonData['invert'] ?? false
          }
        ];

        return Data.fromJson(fixedJsonData);
      } else {
        logger.e('Error parsing badge data: $e');
        rethrow;
      }
    }
  }

  Future<void> shareBadgeData(String filename) async {
    try {
      final directory = await getApplicationDocumentsDirectory();
      final filePath = '${directory.path}/$filename';

      File file = File(filePath);
      if (await file.exists()) {
        final result = await SharePlus.instance
            .share(ShareParams(files: [XFile(filePath)]));
        if (result.status == ShareResultStatus.success) {
          logger.i('File shared successfully');
        } else {
          logger.i('Error sharing file');
        }
      } else {
        logger.i('File not found: $filePath');
      }
    } catch (e) {
      logger.i('Error sharing file: $e');
    }
  }

  Future<void> deleteFile(String filename) async {
    try {
      final directory = await getApplicationDocumentsDirectory();
      final filePath = '${directory.path}/$filename';
      File file = File(filePath);
      if (await file.exists()) {
        await file.delete();
        if (!imageCacheProvider.clipartsCache.containsKey(filename)) {
          await BadgeTextStorage.deleteOriginalText(filename);
        }
        logger.i('File deleted: $filePath');
      } else {
        logger.i('File not found: $filePath');
      }
    } catch (e) {
      logger.i('Error deleting file: $e');
    }
  }

  Future<bool> renameBadge(String oldFilename, String newName) async {
    try {
      newName = newName.trim();
      if (oldFilename.toLowerCase() == FileStorage.badgeTextFilename ||
          !FileStorage.isValidBadgeName(newName)) {
        return false;
      }
      final duplicate =
          await FileStorage.matchingBadgeName(newName, excluding: oldFilename);
      if (duplicate != null) return false;
      final oldPath = await FileStorage.filePath(oldFilename);
      final newFilename = '$newName.json';
      final newPath = await FileStorage.filePath(newFilename);
      final oldFile = File(oldPath);
      if (await File(newPath).exists()) return false;
      final renamed = await oldFile.rename(newPath);
      try {
        await BadgeTextStorage.moveOriginalText(oldFilename, newFilename);
      } catch (_) {
        await renamed.rename(oldPath);
        rethrow;
      }

      final cache = imageCacheProvider.savedBadgeCache;
      final idx = cache.indexWhere((e) => e.key == oldFilename);
      if (idx >= 0) {
        cache[idx] = MapEntry(newFilename, cache[idx].value);
      }
      imageCacheProvider.notify();

      return true;
    } catch (e) {
      logger.e('Error renaming badge: $e');
      return false;
    }
  }

  Future<void> saveImageWithName(
      List<List<bool>> imageData, String customName) async {
    List<List<int>> image = List.generate(
        imageData.length, (i) => List<int>.filled(imageData[i].length, 0));

    for (int i = 0; i < imageData.length; i++) {
      for (int j = 0; j < imageData[i].length; j++) {
        image[i][j] = imageData[i][j] ? 1 : 0;
      }
    }

    String safeName = customName.replaceAll(RegExp(r'[^a-zA-Z0-9_]'), '_');
    String timestamp = DateTime.now().millisecondsSinceEpoch.toString();

    String filename = 'data_${safeName}_$timestamp.json';

    logger.d('Saving named clipart to file: $filename');

    String jsonData = jsonEncode(image);
    await FileStorage.write(filename, jsonData);
    await _addImageDataToCache(image, filename);
  }

  Future<bool> importBadgeFromJson(Map<String, dynamic> json) async {
    try {
      Map<String, dynamic> badgeJson;
      String baseName;
      if (json.containsKey('badge') && json.containsKey('name')) {
        badgeJson = Map<String, dynamic>.from(json['badge'] as Map);
        baseName = (json['name'] as String?)?.trim() ?? '';
      } else {
        badgeJson = json;
        baseName = '';
      }
      if (baseName.isEmpty) {
        baseName = 'Imported Badge';
      }
      await _importBadge(baseName, badgeJson);
      return true;
    } catch (e) {
      logger.i('Error importing badge from QR: $e');
      return false;
    }
  }

  static Map<String, List<List<int>>> _embeddedCliparts(
      Map<String, dynamic> badge) {
    final embedded = badge[_customCliparts];
    final text = badge[BadgeTextStorage.originalTextKey];
    if (embedded == null) return {};
    if (embedded is! Map || text is! String) {
      throw const FormatException('Invalid badge clipart');
    }
    final used = <String, List<List<int>>>{};
    for (final match
        in InlineImageProvider.placeholderPattern.allMatches(text)) {
      final token = match[0]!;
      if (used.containsKey(token) || !embedded.containsKey(token)) continue;
      final pixels = _parseClipart(embedded[token]);
      if (pixels == null ||
          pixels.expand((row) => row).any((p) => p != 0 && p != 1)) {
        throw const FormatException('Invalid badge clipart');
      }
      used[token] = pixels;
    }
    return used;
  }

  Future<void> _importBadge(String baseName, Map<String, dynamic> badge) async {
    if (!FileStorage.isValidBadgeName(baseName)) {
      throw const FormatException('Invalid badge name');
    }
    _validateBadge(badge);
    final names = (await FileStorage.jsonNames())
        .map((name) => name.trim().toLowerCase())
        .toSet();
    String candidate = baseName;
    int counter = 1;
    // Older versions could leave a text entry behind after deleting a badge.
    while (names.contains(candidate.toLowerCase()) ||
        (await BadgeTextStorage.getOriginalText('$candidate.json'))
            .isNotEmpty) {
      candidate = '$baseName (${counter++})';
    }
    final cliparts = _embeddedCliparts(badge);
    if (cliparts.isEmpty) {
      await FileStorage.write('$candidate.json', jsonEncode(badge));
      return;
    }
    if (!imageCacheProvider.isCacheInitialized &&
        imageCacheProvider.clipartsCache.isEmpty) {
      await loadImageCacheFromFiles();
    }
    final known =
        imageCacheProvider.clipartsCache.values.map(jsonEncode).toSet();
    final created = <File>[];
    try {
      for (final pixels in cliparts.values) {
        final content = jsonEncode(pixels);
        if (!known.add(content)) continue;
        final filename = FileStorage.generateUniqueFilename(fromBadge: true);
        created.add(await FileStorage.write(filename, content));
        await _addImageDataToCache(pixels, filename);
      }
      await FileStorage.write('$candidate.json', jsonEncode(badge));
    } catch (_) {
      for (final file in created) {
        imageCacheProvider.removeFromCache(file.uri.pathSegments.last);
        await file.delete();
      }
      rethrow;
    }
  }

  Future<void> importBadgeFile(File file, String filename) async {
    final dot = filename.lastIndexOf('.');
    final extension = filename.substring(dot + 1).toLowerCase();
    if (dot < 0 || (extension != 'json' && extension != 'gif')) {
      throw const FormatException('Only .gif and .json are supported!');
    }
    final name = filename.substring(0, dot).trim();
    if (extension == 'json') {
      final badge = jsonDecode(await file.readAsString());
      if (badge is! Map<String, dynamic>) {
        throw const FormatException('Invalid badge format');
      }
      await _importBadge(name, badge);
    } else {
      final frames =
          imageUtils.convertGifFramesToLEDHex(await file.readAsBytes());
      await _importBadge(name, {
        'messages': [
          {
            'text': frames,
            'flash': false,
            'marquee': false,
            'speed': '0x70',
            'mode': '0x05',
          }
        ],
      });
    }
  }

  Future<bool> importBadgeData(BuildContext context) async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json', 'gif'],
      );

      if (result.isEmpty) {
        ToastUtils().showToast('No file selected');
        return false;
      }

      final pickedFile = result.first;
      await importBadgeFile(File(pickedFile.path!), pickedFile.name);
      return true;
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error importing badge: $e')),
        );
      }
      return false;
    }
  }

  Future<bool> importClipart(BuildContext context) async {
    try {
      final result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );

      if (result.isEmpty) {
        ToastUtils().showToast('No file selected');
        return false;
      }

      final pickedFile = result.first;
      File file = File(pickedFile.path!);

      String originalName = pickedFile.name;

      String baseName =
          originalName.replaceAll(RegExp(r'\.json$', caseSensitive: false), '');

      String safeName = baseName.replaceAll(RegExp(r'[^a-zA-Z0-9_]'), '_');

      if (safeName.isEmpty || safeName == 'data') {
        safeName = 'Imported_Clipart';
      }

      String timestamp = DateTime.now().millisecondsSinceEpoch.toString();
      String newFilename = 'data_${safeName}_$timestamp.json';

      final content = await file.readAsString();
      final rows = _parseClipart(jsonDecode(content));
      if (rows == null) throw const FormatException('Invalid clipart format');
      final bytes = await imageUtils.convert2DListToUint8List(rows);
      await FileStorage.write(newFilename, content);
      imageCacheProvider.clipartsCache[newFilename] = rows;
      addToCache(bytes, newFilename);
      ToastUtils().showToast('Clipart imported successfully!');
      return true;
    } catch (e) {
      logger.i('Error importing clipart: $e');

      return false;
    }
  }

  Future<void> exportClipart(String filename) async {
    try {
      final directory = await getApplicationDocumentsDirectory();
      final filePath = '${directory.path}/$filename';

      File file = File(filePath);
      if (await file.exists()) {
        String cleanName = 'BadgeMagic_Clipart';

        if (filename.startsWith('data_')) {
          String namePart = filename.substring(5);
          int lastUnderscore = namePart.lastIndexOf('_');

          if (lastUnderscore != -1) {
            String extractedName = namePart.substring(0, lastUnderscore);
            if (extractedName.isNotEmpty) {
              cleanName = extractedName;
            }
          }
        }

        String cleanFilename = '$cleanName.json';

        String fileContent = await file.readAsString();
        final tempDir = await getTemporaryDirectory();
        final tempFilePath = '${tempDir.path}/$cleanFilename';

        File tempFile = File(tempFilePath);
        await tempFile.writeAsString(fileContent);

        final result = await SharePlus.instance
            .share(ShareParams(files: [XFile(tempFilePath)]));

        if (result.status == ShareResultStatus.success) {
          logger.i('Clipart exported successfully as $cleanFilename');
        } else {
          logger.i('Error exporting clipart');
        }
      } else {
        logger.i('Clipart file not found: $filePath');
      }
    } catch (e) {
      logger.i('Error exporting clipart: $e');
    }
  }
}
