import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/database/app_database.dart';
import 'package:kawi/core/utils/app_data_directory.dart';
import 'package:kawi/features/library/services/document_ingestion_service.dart';
import 'package:kawi/features/tts/services/voice_manager_service.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

class _ConfigurablePathProvider extends PathProviderPlatform {
  _ConfigurablePathProvider({
    this.documentsPath,
    this.supportPath,
  });

  String? documentsPath;
  String? supportPath;

  @override
  Future<String?> getApplicationDocumentsPath() async => documentsPath;

  @override
  Future<String?> getApplicationSupportPath() async => supportPath;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempRoot;
  late PathProviderPlatform originalPlatform;

  setUp(() async {
    originalPlatform = PathProviderPlatform.instance;
    tempRoot = await Directory.systemTemp.createTemp('kawi_data_dir_test_');
  });

  tearDown(() async {
    PathProviderPlatform.instance = originalPlatform;
    if (tempRoot.existsSync()) {
      await tempRoot.delete(recursive: true);
    }
  });

  group('getKawiDataDirectory', () {
    test('returns Documents directory when available and creates it if missing', () async {
      final docsPath = p.join(tempRoot.path, 'docs_missing');
      final supportPath = p.join(tempRoot.path, 'support_unused');
      PathProviderPlatform.instance = _ConfigurablePathProvider(
        documentsPath: docsPath,
        supportPath: supportPath,
      );

      final result = await getKawiDataDirectory();
      expect(result.path, docsPath);
      expect(result.existsSync(), isTrue);
      expect(Directory(supportPath).existsSync(), isFalse);
    });

    test('falls back on Linux to getApplicationSupportDirectory when Documents is missing', () async {
      final supportPath = p.join(tempRoot.path, 'app_support');
      PathProviderPlatform.instance = _ConfigurablePathProvider(
        supportPath: supportPath,
      );

      final result = await getKawiDataDirectory(isLinuxOverride: true);
      expect(result.path, supportPath);
      expect(result.existsSync(), isTrue);
    });

    test('falls back on Linux to XDG_DATA_HOME/kawi when support dir also fails', () async {
      final xdgDataHome = p.join(tempRoot.path, 'xdg_data');

      final result = await getKawiDataDirectory(
        isLinuxOverride: true,
        documentsDirProvider: () async =>
            throw MissingPlatformDirectoryException('no docs'),
        supportDirProvider: () async =>
            throw MissingPluginException('no support channel in isolate'),
        environment: {
          'XDG_DATA_HOME': xdgDataHome,
          'HOME': p.join(tempRoot.path, 'home_ignored'),
        },
      );

      expect(result.path, p.join(xdgDataHome, 'kawi'));
      expect(result.existsSync(), isTrue);
    });

    test('falls back on Linux to HOME/.local/share/kawi when XDG_DATA_HOME is empty', () async {
      final homeDir = p.join(tempRoot.path, 'home_user');

      final result = await getKawiDataDirectory(
        isLinuxOverride: true,
        documentsDirProvider: () async =>
            throw MissingPlatformDirectoryException('no docs'),
        supportDirProvider: () async =>
            throw MissingPlatformDirectoryException('no support'),
        environment: {
          'XDG_DATA_HOME': '   ',
          'HOME': homeDir,
        },
      );

      expect(result.path, p.join(homeDir, '.local', 'share', 'kawi'));
      expect(result.existsSync(), isTrue);
    });

    test('throws MissingPlatformDirectoryException when Linux fallbacks are all unavailable', () async {
      await expectLater(
        () => getKawiDataDirectory(
          isLinuxOverride: true,
          documentsDirProvider: () async =>
              throw MissingPlatformDirectoryException('no docs'),
          supportDirProvider: () async =>
              throw MissingPlatformDirectoryException('no support'),
          environment: const {},
        ),
        throwsA(isA<MissingPlatformDirectoryException>()),
      );
    });

    test('rethrows MissingPlatformDirectoryException on non-Linux platforms', () async {
      await expectLater(
        () => getKawiDataDirectory(
          isLinuxOverride: false,
          documentsDirProvider: () async =>
              throw MissingPlatformDirectoryException('no docs'),
          supportDirProvider: () async => Directory(tempRoot.path),
          environment: {'HOME': tempRoot.path},
        ),
        throwsA(isA<MissingPlatformDirectoryException>()),
      );
    });

    test('VoiceManagerService and DocumentIngestionService succeed when Documents dir is null on Linux', () async {
      final supportPath = p.join(tempRoot.path, 'support_integration');
      PathProviderPlatform.instance = _ConfigurablePathProvider(
        supportPath: supportPath,
      );

      final voices = await VoiceManagerService().loadAllVoices();
      expect(voices, isNotEmpty);

      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      final ingestion = DocumentIngestionService(db);
      final samplePdf = File('test_assets/sample.pdf');
      if (samplePdf.existsSync()) {
        final doc = await ingestion.ingestSingleFile(samplePdf);
        expect(doc, isNotNull);
        expect(doc!.filePath, startsWith(p.join(supportPath, 'kawi', 'documents')));
        expect(File(doc.filePath).existsSync(), isTrue);
      }
    });
  });
}
