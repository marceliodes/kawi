import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kawi/core/utils/app_update_service.dart';

void main() {
  group('AppUpdateService.isNewerVersion', () {
    test('detects newer major, minor, and patch versions', () {
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '0.9.4+5',
          candidateVersion: 'v1.0.0',
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0+6',
          candidateVersion: 'v1.0.1',
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0',
          candidateVersion: '1.1.0',
        ),
        isTrue,
      );
    });

    test('treats equal versions with v prefix or build metadata as not newer', () {
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0+6',
          candidateVersion: 'v1.0.0',
        ),
        isFalse,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '0.9.4+5',
          candidateVersion: '0.9.4',
        ),
        isFalse,
      );
    });

    test('treats older candidate versions as not newer', () {
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.1.0',
          candidateVersion: 'v1.0.0',
        ),
        isFalse,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.1',
          candidateVersion: '1.0.0',
        ),
        isFalse,
      );
    });

    test('handles prerelease precedence cleanly', () {
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0-rc.1',
          candidateVersion: 'v1.0.0',
        ),
        isTrue,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0',
          candidateVersion: 'v1.0.0-rc.1',
        ),
        isFalse,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0-beta.1',
          candidateVersion: 'v1.0.0-beta.2',
        ),
        isTrue,
      );
    });

    test('returns null for malformed version strings', () {
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0',
          candidateVersion: '',
        ),
        isNull,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0',
          candidateVersion: 'invalid',
        ),
        isNull,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0',
          candidateVersion: 'v1.x.0',
        ),
        isNull,
      );
      expect(
        AppUpdateService.isNewerVersion(
          currentVersion: '1.0.0',
          candidateVersion: '1.0.0-',
        ),
        isNull,
      );
    });
  });

  group('AppUpdateService.selectDownloadUrl', () {
    const assets = [
      ReleaseAsset(
        name: 'kawi-1.0.0-universal.apk',
        downloadUrl: 'https://example.com/kawi-1.0.0-universal.apk',
      ),
      ReleaseAsset(
        name: 'kawi-1.0.0-android-arm64.apk',
        downloadUrl: 'https://example.com/kawi-1.0.0-android-arm64.apk',
      ),
      ReleaseAsset(
        name: 'kawi-1.0.0-portable.zip',
        downloadUrl: 'https://example.com/kawi-1.0.0-portable.zip',
      ),
      ReleaseAsset(
        name: 'kawi-1.0.0-windows-x64.zip',
        downloadUrl: 'https://example.com/kawi-1.0.0-windows-x64.zip',
      ),
      ReleaseAsset(
        name: 'kawi-1.0.0-linux-x64.tar.gz',
        downloadUrl: 'https://example.com/kawi-1.0.0-linux-x64.tar.gz',
      ),
      ReleaseAsset(
        name: 'kawi-1.0.0-linux-x64.AppImage',
        downloadUrl: 'https://example.com/kawi-1.0.0-linux-x64.AppImage',
      ),
    ];

    test('prefers platform-specific suffixes over generic extensions', () {
      expect(
        AppUpdateService.selectDownloadUrl(
          assets: assets,
          platform: UpdatePlatform.android,
        ),
        'https://example.com/kawi-1.0.0-android-arm64.apk',
      );
      expect(
        AppUpdateService.selectDownloadUrl(
          assets: assets,
          platform: UpdatePlatform.windows,
        ),
        'https://example.com/kawi-1.0.0-windows-x64.zip',
      );
      expect(
        AppUpdateService.selectDownloadUrl(
          assets: assets,
          platform: UpdatePlatform.linux,
        ),
        'https://example.com/kawi-1.0.0-linux-x64.AppImage',
      );
    });

    test('falls back to generic extension when specific suffix is absent', () {
      const genericAssets = [
        ReleaseAsset(
          name: 'kawi-1.0.0.apk',
          downloadUrl: 'https://example.com/kawi-1.0.0.apk',
        ),
      ];
      expect(
        AppUpdateService.selectDownloadUrl(
          assets: genericAssets,
          platform: UpdatePlatform.android,
        ),
        'https://example.com/kawi-1.0.0.apk',
      );
    });

    test('falls back to download page when no matching asset or on other OS', () {
      expect(
        AppUpdateService.selectDownloadUrl(
          assets: assets,
          platform: UpdatePlatform.other,
        ),
        AppUpdateService.fallbackDownloadUrl,
      );
      expect(
        AppUpdateService.selectDownloadUrl(
          assets: const [],
          platform: UpdatePlatform.linux,
        ),
        AppUpdateService.fallbackDownloadUrl,
      );
    });
  });

  group('AppUpdateService.checkForUpdates', () {
    test('returns UpdateAvailable with matched platform asset URL', () async {
      final client = MockClient((request) async {
        expect(request.headers['Accept'], 'application/vnd.github+json');
        return http.Response(
          jsonEncode({
            'tag_name': 'v1.0.0',
            'html_url': 'https://github.com/marceliodes/kawi/releases/tag/v1.0.0',
            'assets': [
              {
                'name': 'kawi-1.0.0-linux-x64.AppImage',
                'browser_download_url':
                    'https://github.com/marceliodes/kawi/releases/download/v1.0.0/kawi-1.0.0-linux-x64.AppImage',
              },
              {
                'name': 'kawi-1.0.0-android-arm64.apk',
                'browser_download_url':
                    'https://github.com/marceliodes/kawi/releases/download/v1.0.0/kawi-1.0.0-android-arm64.apk',
              },
            ],
          }),
          200,
        );
      });

      final service = AppUpdateService(
        client: client,
        platform: UpdatePlatform.linux,
      );
      final result = await service.checkForUpdates(currentVersion: '0.9.4+5');

      expect(result, isA<UpdateAvailable>());
      final available = result as UpdateAvailable;
      expect(available.latestVersion, '1.0.0');
      expect(
        available.downloadUrl,
        'https://github.com/marceliodes/kawi/releases/download/v1.0.0/kawi-1.0.0-linux-x64.AppImage',
      );
      expect(
        available.releaseNotesUrl,
        'https://github.com/marceliodes/kawi/releases/tag/v1.0.0',
      );
    });

    test('returns UpdateUpToDate when current matches latest', () async {
      final client = MockClient((_) async {
        return http.Response(
          jsonEncode({
            'tag_name': 'v1.0.0',
            'html_url': 'https://github.com/marceliodes/kawi/releases/tag/v1.0.0',
            'assets': [],
          }),
          200,
        );
      });

      final service = AppUpdateService(
        client: client,
        platform: UpdatePlatform.linux,
      );
      final result = await service.checkForUpdates(currentVersion: '1.0.0+6');
      expect(result, isA<UpdateUpToDate>());
    });

    test('returns UpdateCheckError on HTTP error, timeout, or network failure', () async {
      final notFoundService = AppUpdateService(
        client: MockClient((_) async => http.Response('Not Found', 404)),
      );
      expect(
        await notFoundService.checkForUpdates(currentVersion: '1.0.0'),
        isA<UpdateCheckError>(),
      );

      final rateLimitService = AppUpdateService(
        client: MockClient((_) async => http.Response('Forbidden', 403)),
      );
      expect(
        await rateLimitService.checkForUpdates(currentVersion: '1.0.0'),
        isA<UpdateCheckError>(),
      );

      final offlineService = AppUpdateService(
        client: MockClient((_) async => throw const SocketException('offline')),
      );
      expect(
        await offlineService.checkForUpdates(currentVersion: '1.0.0'),
        isA<UpdateCheckError>(),
      );

      final timeoutService = AppUpdateService(
        client: MockClient((_) async => throw TimeoutException('timed out')),
      );
      expect(
        await timeoutService.checkForUpdates(currentVersion: '1.0.0'),
        isA<UpdateCheckError>(),
      );
    });
  });
}
