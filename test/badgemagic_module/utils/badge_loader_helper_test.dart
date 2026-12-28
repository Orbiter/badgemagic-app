import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:badgemagic/others/file_helper.dart';
import 'package:badgemagic/others/file_storage.dart';
import 'package:badgemagic/providers/font_provider.dart';
import 'package:badgemagic/providers/saved_badge_provider.dart';
import 'package:badgemagic/storage/badge_loader_helper.dart';
import 'package:badgemagic/storage/badge_text_storage.dart';
import 'package:badgemagic/utils/qr_code_helper.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:get_it/get_it.dart';
import 'package:badgemagic/providers/inline_image_provider.dart';

// Mocks for path_provider to use a temp directory for tests
typedef TestCallback = Future<void> Function(Directory tempDir);
Future<void> withTempDir(TestCallback callback) async {
  final tempDir = await Directory.systemTemp.createTemp('badgemagic_test_');
  final oldProvider = PathProviderPlatform.instance;
  PathProviderPlatform.instance = _FakePathProvider(tempDir.path);
  try {
    await callback(tempDir);
  } finally {
    PathProviderPlatform.instance = oldProvider;
    await tempDir.delete(recursive: true);
  }
}

class _FakePathProvider extends PathProviderPlatform {
  final String path;
  _FakePathProvider(this.path);
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // Register a dummy InlineImageProvider so FileHelper/GetIt works in tests.
  setUp(() {
    if (!GetIt.I.isRegistered<InlineImageProvider>()) {
      GetIt.I.registerSingleton<InlineImageProvider>(InlineImageProvider());
      addTearDown(() => GetIt.I.unregister<InlineImageProvider>());
    }
  });

  group('Saved file identification', () {
    const badge = '{"messages":[{"text":["00"],"mode":"0","speed":"1"}]}';

    test('badge lists use JSON content even for names containing data_',
        () async {
      await withTempDir((dir) async {
        const names = ['Hello.json', 'sensor_data_1.json', 'data_logger.json'];
        for (final name in names) {
          await File('${dir.path}/$name').writeAsString(badge);
        }
        await File('${dir.path}/badge_original_texts.json')
            .writeAsString('{"Hello.json":"Hello"}');
        await File('${dir.path}/other.json')
            .writeAsString('{"messages":"bad"}');
        await File('${dir.path}/data_heart.json').writeAsString('[[1]]');

        final helper = FileHelper();
        final provider = helper.imageCacheProvider;
        await helper.getBadgeDataFiles();
        expect(
            provider.savedBadgeCache.map((e) => e.key), unorderedEquals(names));
        await provider.reloadSavedBadgeCache();
        expect(
            provider.savedBadgeCache.map((e) => e.key), unorderedEquals(names));
      });
    });

    test('startup skips damaged files and loads clipart without changing files',
        () async {
      await withTempDir((dir) async {
        const files = {
          'data_heart_123.json': '[[0,1],[1,0]]',
          'star.json': '[[1,1]]',
          'data_broken.json': '{',
          'data_empty.json': '[]',
          'data_ragged.json': '[[1,0],[1]]',
          'data_bad_pixel.json': '[[1,"x"]]',
          'data_badge.json': badge,
          'empty_badge.json': '{"messages":[]}',
          'broken_badge.json': '{"messages":[null]}',
          'badge_original_texts.json': '{"data_badge.json":"Hello"}',
        };
        for (final entry in files.entries) {
          await File('${dir.path}/${entry.key}').writeAsString(entry.value);
        }

        final helper = FileHelper();
        await helper.loadImageCacheFromFiles();
        final provider = helper.imageCacheProvider;
        expect(provider.savedBadgeCache.single.key, 'data_badge.json');
        const cliparts = ['data_heart_123.json', 'star.json'];
        expect(provider.clipartsCache.keys, unorderedEquals(cliparts));
        expect(
            provider.imageCache.keys.whereType<List>().map((key) => key.first),
            unorderedEquals(cliparts));
        expect(dir.listSync().length, files.length);
        for (final entry in files.entries) {
          expect(await File('${dir.path}/${entry.key}').readAsString(),
              entry.value);
        }
      });
    });
  });

  group('Saving and importing badges', () {
    const badge =
        '{"messages":[{"text":["aa"],"mode":"0x00","speed":"0x10","invert":true}]}';

    setUpAll(() {
      GetIt.I.registerSingleton<FontProvider>(FontProvider());
    });

    Future<bool> save(String name, String message, {bool overwrite = false}) {
      return SavedBadgeProvider().saveBadgeData(
          name, message, false, false, false, 1, 0,
          overwrite: overwrite);
    }

    test('invalid names and failed writes leave no badge or original text',
        () async {
      await withTempDir((dir) async {
        for (final name in [
          '',
          '   ',
          '.',
          '..',
          '27/12 talk',
          r'a\b',
          'badge_original_texts'
        ]) {
          expect(await save(name, 'Hi'), isFalse, reason: name);
        }
        expect(dir.listSync(), isEmpty);
        final target = await Directory('${dir.path}/Busy.json').create();
        expect(await save('Busy', 'Hi'), isFalse);
        expect(dir.listSync().single.path, target.path);
      });
    });

    test('only an explicit overwrite replaces a badge and its original text',
        () async {
      await withTempDir((dir) async {
        expect(await save('Demo', 'Hi'), isTrue);
        final file = File('${dir.path}/Demo.json');
        final previous = await file.readAsString();
        expect(await save('demo', 'Bye'), isFalse);
        await expectLater(FileStorage.write('Demo.json', 'replacement'),
            throwsA(isA<FileSystemException>()));
        expect(await file.readAsString(), previous);
        expect(await BadgeTextStorage.getOriginalText('Demo.json'), 'Hi');
        expect(await save('Demo', 'Bye', overwrite: true), isTrue);
        expect(await file.readAsString(), isNot(previous));
        expect(jsonDecode(await file.readAsString())['originalText'], 'Bye');
        expect(await BadgeTextStorage.getOriginalText('Demo.json'), 'Bye');
        expect(await FileHelper().renameBadge('Demo.json', 'New'), isTrue);
        expect(await BadgeTextStorage.getOriginalText('New.json'), 'Bye');
        expect(dir.listSync(), hasLength(2));
      });
    });

    test('JSON and QR copies retain editable text without local text entries',
        () async {
      await withTempDir((dir) async {
        const text = ' Hi | Bye ';
        expect(await save('Demo', text), isTrue);
        final helper = FileHelper();
        final source = File('${dir.path}/Demo.json');
        final cached = helper.imageCacheProvider.savedBadgeCache
            .firstWhere((entry) => entry.key == 'Demo.json')
            .value;
        expect(cached.containsKey('customCliparts'), isFalse);
        await helper.importBadgeFile(source, 'Copy.json');
        final qr = QrCodeHelper.encode(cached, 'Scanned');
        expect(await helper.importBadgeFromJson(QrCodeHelper.decode(qr!)!),
            isTrue);

        for (final name in ['Copy.json', 'Scanned.json']) {
          expect(await BadgeTextStorage.getOriginalText(name), isEmpty);
          final (editable, _, saved) =
              await BadgeLoaderHelper.loadBadgeDataAndText(name);
          expect(editable, text);
          expect(saved!['messages'], cached['messages']);
        }
      });
    });

    test('JSON and QR restore only used clipart and remap local IDs on edit',
        () async {
      final helper = FileHelper();
      final images = helper.imageCacheProvider;
      void resetCache(int slots) {
        images.imageCache = {for (var i = 0; i < slots; i++) i: null};
        images.clipartsCache.clear();
        images.savedBadgeCache.clear();
      }

      await withTempDir((sender) async {
        resetCache(1);
        images.vectors = ['assets/vectors/clip_apple.svg'];
        await helper.saveImageWithName([
          [true, false, true]
        ], 'Used');
        await helper.saveImageWithName([
          [true, true]
        ], 'Unused');
        expect(await save('Demo', 'A<<01>>|<<00>><<01>>'), isTrue);
        final source = File('${sender.path}/Demo.json');
        final original = await source.readAsString();
        final badge = images.savedBadgeCache.single.value;
        expect(badge['customCliparts'], {
          '<<01>>': [
            [1, 0, 1]
          ]
        });
        final qr = QrCodeHelper.encode(badge, 'Scanned')!;

        await withTempDir((receiver) async {
          resetCache(1);
          await helper.saveImageWithName([
            [false, true]
          ], 'Existing');
          final existing = images.clipartsCache.keys.single;
          await helper.importBadgeFile(source, 'Copy.json');
          expect(images.clipartsCache, hasLength(2));
          expect(await helper.importBadgeFromJson(QrCodeHelper.decode(qr)!),
              isTrue);
          expect(images.clipartsCache, hasLength(2));
          expect(await helper.readFromFile(existing), [
            [0, 1]
          ]);
          expect(await source.readAsString(), original);
          final (text, _, _) =
              await BadgeLoaderHelper.loadBadgeDataAndText('Copy.json');
          expect(text, 'A<<02>>|<<00>><<02>>');

          // A rebuilt cache can assign different IDs, including three digits.
          resetCache(100);
          await helper.loadImageCacheFromFiles();
          final restored =
              images.clipartsCache.keys.singleWhere((k) => k != existing);
          final index = (images.clipartKey(restored) as List)[1];
          for (final name in ['Copy.json', 'Scanned.json']) {
            final file = File('${receiver.path}/$name');
            final before = await file.readAsString();
            final (editable, _, saved) =
                await BadgeLoaderHelper.loadBadgeDataAndText(name);
            expect(editable, 'A<<$index>>|<<00>><<$index>>');
            expect(saved!['messages'], badge['messages']);
            expect(await file.readAsString(), before);
            expect(await save(name.split('.').first, editable, overwrite: true),
                isTrue);
            final updated = await helper.readFromFile(name);
            expect(updated['messages'], badge['messages']);
          }
          expect(images.clipartsCache, hasLength(2));
        });
      });
    });

    test('invalid embedded clipart cannot leave partial imports', () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final data = jsonDecode(badge)
          ..['originalText'] = '<<60>><<61>>'
          ..['customCliparts'] = {
            '<<60>>': [
              [1]
            ],
            '<<61>>': [
              [0, 2]
            ],
          };
        expect(await helper.importBadgeFromJson(data), isFalse);
        expect(dir.listSync(), isEmpty);

        // A filesystem error after the clipart write must roll it back too.
        data['originalText'] = '<<60>>';
        expect(
            await helper.importBadgeFromJson({
              'name': 'x' * 300,
              'badge': data,
            }),
            isFalse);
        expect(dir.listSync(), isEmpty);
        expect(helper.imageCacheProvider.clipartsCache, isEmpty);
        expect(helper.imageCacheProvider.imageCache, isEmpty);
      });
    });

    test('importing clipart keeps legacy symbols in place after restart',
        () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final images = helper.imageCacheProvider;
        final original = File('${dir.path}/data_original.json');
        await original.writeAsString('[[1,0,1]]');
        await original.setLastModified(DateTime(2020));
        images.imageCache = {0: null};
        await helper.loadImageCacheFromFiles();
        const text = 'A<<01>>';
        final expected =
            await SavedBadgeProvider().converters.messageTohex(text, false);
        final old = File('${dir.path}/Old.json');
        final data = jsonDecode(badge);
        data['messages'][0]['text'] = expected;
        final content = jsonEncode(data);
        await old.writeAsString(content);
        await BadgeTextStorage.saveOriginalText('Old.json', text);

        final incoming = jsonDecode(badge)
          ..['originalText'] = '<<01>>'
          ..['customCliparts'] = {
            '<<01>>': [
              [1, 1, 1]
            ]
          };
        expect(await helper.importBadgeFromJson(incoming), isTrue);
        images.imageCache = {0: null};
        await helper.loadImageCacheFromFiles();
        final (editable, _, _) =
            await BadgeLoaderHelper.loadBadgeDataAndText('Old.json');
        expect(
            await SavedBadgeProvider().converters.messageTohex(editable, false),
            expected);
        expect(await old.readAsString(), content);
        expect(await original.readAsString(), '[[1,0,1]]');
        expect(images.clipartsCache, hasLength(2));
      });
    });

    test('missing imported symbols never pick up personal clipart', () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final images = helper.imageCacheProvider;
        images.imageCache[0] = null;
        images.vectors = ['assets/vectors/clip_apple.svg'];
        await helper.saveImageWithName([
          [true, false, true]
        ], 'Personal');
        final incoming = jsonDecode(badge)..['originalText'] = 'A<<01>><<00>>';
        expect(
            await helper
                .importBadgeFromJson({'name': 'Copy', 'badge': incoming}),
            isTrue);
        final (text, _, _) =
            await BadgeLoaderHelper.loadBadgeDataAndText('Copy.json');
        expect(text, 'A?<<00>>');
        expect(await helper.readFromFile('Copy.json'), incoming);
        expect(await save('Copy', text, overwrite: true), isTrue);
        final updated = await helper.readFromFile('Copy.json');
        expect(updated.containsKey('customCliparts'), isFalse);
        incoming['customCliparts'] = {
          '<<02>>': [
            [1]
          ]
        };
        incoming['originalText'] = '<<02>><<01>>';
        expect(await helper.editableBadgeText(null, incoming), '<<02>>?');
      });
    });

    test('a deleted symbol stays editable without recreating the library file',
        () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final images = helper.imageCacheProvider;
        await helper.saveImageWithName([
          [true, false, true]
        ], 'Example');
        final name = images.clipartsCache.keys.single;
        expect(await save('Demo', 'A<<00>>'), isTrue);
        await helper.deleteFile(name);
        images.removeFromCache(name);
        final (text, _, original) =
            await BadgeLoaderHelper.loadBadgeDataAndText('Demo.json');
        expect(images.clipartsCache, isEmpty);
        expect(dir.listSync(), hasLength(2));
        expect(await save('Demo', text, overwrite: true), isTrue);
        final updated = await helper.readFromFile('Demo.json');
        expect(updated['messages'], original!['messages']);
        expect(updated['customCliparts'], original['customCliparts']);
      });
    });

    test(
        'embedded text takes priority and invalid metadata falls back without rewriting',
        () async {
      await withTempDir((dir) async {
        const name = 'Demo.json';
        final file = File('${dir.path}/$name');
        await BadgeTextStorage.saveOriginalText(name, 'Local');
        for (final value in ['Héllo', '  ', 42, null]) {
          final data = jsonDecode(badge)..['originalText'] = value;
          final content = jsonEncode(data);
          await file.writeAsString(content);
          final (text, _, _) =
              await BadgeLoaderHelper.loadBadgeDataAndText(name);
          expect(text, value == 'Héllo' ? 'Héllo' : 'Local');
          expect(await file.readAsString(), content);
        }
        expect(await BadgeTextStorage.getOriginalText(name), 'Local');
      });
    });

    test('overlapping saves keep both original texts', () async {
      await withTempDir((dir) async {
        expect(await Future.wait([save('One', 'Hi'), save('Two', 'Bye')]),
            [true, true]);
        expect(await BadgeTextStorage.getOriginalText('One.json'), 'Hi');
        expect(await BadgeTextStorage.getOriginalText('Two.json'), 'Bye');
      });
    });

    test('one invalid original text does not block unrelated reads and writes',
        () async {
      await withTempDir((dir) async {
        final file = File('${dir.path}/badge_original_texts.json');
        const content = '{"Good.json":"Good","Old.json":null,"Extra.json":42}';
        await file.writeAsString(content);
        expect(await BadgeTextStorage.getOriginalText('Good.json'), 'Good');
        expect(await BadgeTextStorage.getOriginalText('Old.json'), isEmpty);
        expect(await file.readAsString(), content);
        expect(await save('New', 'Hi'), isTrue);
        expect(jsonDecode(await file.readAsString()), {
          ...jsonDecode(content) as Map,
          'New.json': 'Hi',
        });
      });
    });

    test('damaged original-text storage leaves previous files and cache intact',
        () async {
      await withTempDir((dir) async {
        final file = File('${dir.path}/Demo.json');
        await file.writeAsString(badge);
        final texts = File('${dir.path}/badge_original_texts.json');
        await texts.writeAsString('{');
        final helper = FileHelper();
        await helper.getBadgeDataFiles();
        expect(await save('Demo', 'Hi', overwrite: true), isFalse);
        expect(await save('New', 'Hi'), isFalse);
        expect(await helper.renameBadge('Demo.json', 'New'), isFalse);
        expect(await file.readAsString(), badge);
        expect(await texts.readAsString(), '{');
        expect(dir.listSync(), hasLength(2));
        expect(helper.imageCacheProvider.savedBadgeCache.single.value,
            jsonDecode(badge));
      });
    });

    test('JSON and GIF imports keep the original and choose the next suffix',
        () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final original = File('${dir.path}/Demo.json');
        await original.writeAsString(badge);
        await BadgeTextStorage.saveOriginalText('Demo.json', 'Hi');
        final source = File('${dir.path}/source');
        final incoming = badge.replaceFirst('aa', 'ff');
        await source.writeAsString(incoming);
        await helper.importBadgeFile(source, 'Demo.JSON');
        await helper.importBadgeFile(File('assets/gifs/ghost.gif'), 'Demo.GIF');
        expect(await original.readAsString(), badge);
        expect(await BadgeTextStorage.getOriginalText('Demo.json'), 'Hi');
        expect(
            jsonDecode(await File('${dir.path}/Demo (1).json').readAsString()),
            jsonDecode(incoming));
        final gif = await helper.readFromFile('Demo (2).json');
        expect(gif.containsKey('originalText'), isFalse);
        expect(gif['messages'][0]['mode'], '0x05');
        expect(gif['messages'][0]['text'], isNotEmpty);
      });
    });

    test('a reused filename cannot lend old text to an imported badge',
        () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        expect(await save('Demo', 'Previous'), isTrue);
        await helper.deleteFile('Demo.json');
        expect(
            await helper.importBadgeFromJson({
              'name': 'Demo',
              'badge': jsonDecode(badge),
            }),
            isTrue);
        final (text, _, _) =
            await BadgeLoaderHelper.loadBadgeDataAndText('Demo.json');
        expect(text, isNot('Previous'));

        // A deletion before the update may already have left orphaned text.
        await BadgeTextStorage.saveOriginalText('Old.json', 'Unrelated');
        await helper.importBadgeFile(File('${dir.path}/Demo.json'), 'Old.json');
        expect(await helper.readFromFile('Old (1).json'), jsonDecode(badge));
        expect(await BadgeTextStorage.getOriginalText('Old.json'), 'Unrelated');
      });
    });

    test('imports respect eight slots and editing preserves the other seven',
        () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final messages = List.generate(
            8,
            (i) => <String, dynamic>{
                  'mode': '0x00',
                  'speed': '0x10',
                  'invert': true,
                  'text': ['0$i'],
                });
        final data = {
          'name': 'Multi',
          'badge': {'messages': messages}
        };
        messages.add(messages.first);
        expect(await helper.importBadgeFromJson(data), isFalse);
        expect(dir.listSync(), isEmpty);
        messages.removeLast();
        expect(await helper.importBadgeFromJson(data), isTrue);
        expect(await save('Multi', 'Hi', overwrite: true), isTrue);
        final edited = await helper.readFromFile('Multi.json');
        expect(edited['messages'][0]['text'], isNot(messages.first['text']));
        expect(edited['messages'].skip(1), messages.skip(1));
      });
    });

    test('invalid imports and badge overwrites cannot replace clipart',
        () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final file = File('${dir.path}/Demo.json');
        await file.writeAsString('[[1]]');
        expect(await save('Demo', 'Hi', overwrite: true), isFalse);
        final invalid = jsonDecode(badge.replaceFirst('aa', 'zz'));
        expect(await helper.importBadgeFromJson(invalid), isFalse);
        await expectLater(
            helper.importBadgeFile(file, 'Demo.json'), throwsFormatException);
        expect(await file.readAsString(), '[[1]]');
        expect(dir.listSync(), hasLength(1));
      });
    });

    test('QR import preserves fields and avoids case-insensitive collisions',
        () async {
      await withTempDir((dir) async {
        final original = File('${dir.path}/Demo.json');
        await original.writeAsString('original');
        final helper = FileHelper();
        final result = await helper.importBadgeFromJson({
          'name': ' demo ',
          'badge': jsonDecode(badge),
        });
        expect(result, isTrue);
        expect(await original.readAsString(), 'original');
        final copy = File('${dir.path}/demo (1).json');
        expect(jsonDecode(await copy.readAsString()), jsonDecode(badge));
      });
    });

    test('rename and QR import reject unsafe and reserved names', () async {
      await withTempDir((dir) async {
        final helper = FileHelper();
        final original = File('${dir.path}/Demo.json');
        await original.writeAsString(badge);
        for (final name in ['27/12 talk', r'a\b', 'Badge_Original_Texts']) {
          expect(await helper.renameBadge('Demo.json', name), isFalse);
          expect(
              await helper.importBadgeFromJson({
                'name': name,
                'badge': jsonDecode(badge),
              }),
              isFalse);
        }
        expect(await original.readAsString(), badge);
        expect(dir.listSync(), hasLength(1));
      });
    });
  });

  group('BadgeLoaderHelper', () {
    test('loads badge data and original text correctly', () async {
      await withTempDir((dir) async {
        // Arrange
        final badgeFilename = 'badge1.json';
        final badgeData =
            '{"messages":[{"text":["Test123"],"flash":true,"marquee":false,"mode":"0","speed":"1"}],"invert":true}';
        final badgeFile = File('${dir.path}/$badgeFilename');
        await badgeFile.writeAsString(badgeData);
        await BadgeTextStorage.saveOriginalText(badgeFilename, 'Test123');

        // Act
        final (text, data, map) =
            await BadgeLoaderHelper.loadBadgeDataAndText(badgeFilename);

        // Assert
        expect(text, 'Test123');
        expect(data.messages[0].text, isA<List<String>>());
        expect(data.messages[0].text[0], 'Test123');
        expect(map!['invert'], true);
      });
    });

    test('falls back to Hello if original text missing', () async {
      await withTempDir((dir) async {
        final badgeFilename = 'badge2.json';
        final badgeData =
            '{"messages":[{"text":["FallbackTest"],"flash":false,"marquee":true,"mode":"1","speed":"2"}],"invert":false}';
        final badgeFile = File('${dir.path}/$badgeFilename');
        await badgeFile.writeAsString(badgeData);
        // Do NOT save original text

        final (text, data, map) =
            await BadgeLoaderHelper.loadBadgeDataAndText(badgeFilename);
        expect(text, 'Hello');
        expect(data.messages[0].text, isA<List<String>>());
        expect(data.messages[0].text[0], 'FallbackTest');
        expect(map!['invert'], false);
      });
    });

    test('throws if badge file missing', () async {
      await withTempDir((dir) async {
        final badgeFilename = 'doesnotexist.json';
        expect(
          () async =>
              await BadgeLoaderHelper.loadBadgeDataAndText(badgeFilename),
          throwsException,
        );
      });
    });

    test('parses animation mode from int and string', () {
      expect(BadgeLoaderHelper.parseAnimationMode(1), 1);
      expect(BadgeLoaderHelper.parseAnimationMode('1'), 1);
      expect(BadgeLoaderHelper.parseAnimationMode('BadgeMode.left'), 0);
      expect(BadgeLoaderHelper.parseAnimationMode('BadgeMode.right'), 1);
      expect(BadgeLoaderHelper.parseAnimationMode('BadgeMode.fixed'), 4);
      expect(BadgeLoaderHelper.parseAnimationMode('unknown'), 0);
    });
  });
}
