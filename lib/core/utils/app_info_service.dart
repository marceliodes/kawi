import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Runtime application metadata and environment info for the About & Diagnostics view.
class KawiAppInfo {
  const KawiAppInfo({
    required this.appName,
    required this.appId,
    required this.version,
    required this.buildNumber,
    required this.osSummary,
    required this.cpuCores,
  });

  static const String defaultAppId = 'id.web.marcelio.kawi';
  static const String fallbackVersion = '0.9.0';
  static const String fallbackBuildNumber = '1';

  final String appName;
  final String appId;
  final String version;
  final String buildNumber;
  final String osSummary;
  final int cpuCores;

  String get versionWithBuild =>
      buildNumber.isNotEmpty ? '$version+$buildNumber' : version;

  String get displayVersion => 'v$versionWithBuild';

  static KawiAppInfo fallback() {
    return KawiAppInfo(
      appName: 'Kawi',
      appId: defaultAppId,
      version: fallbackVersion,
      buildNumber: fallbackBuildNumber,
      osSummary:
          '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      cpuCores: Platform.numberOfProcessors,
    );
  }

  /// Loads version metadata from Flutter's bundled `version.json`, falling back
  /// gracefully in test or unbundled environments.
  static Future<KawiAppInfo> load() async {
    var version = fallbackVersion;
    var buildNumber = fallbackBuildNumber;

    try {
      final raw = await rootBundle.loadString('version.json');
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final parsedVersion = decoded['version']?.toString().trim();
        final parsedBuild = decoded['build_number']?.toString().trim();
        if (parsedVersion != null && parsedVersion.isNotEmpty) {
          version = parsedVersion;
        }
        if (parsedBuild != null && parsedBuild.isNotEmpty) {
          buildNumber = parsedBuild;
        }
      }
    } catch (_) {
      // Unbundled test environments fall back to compile-time defaults.
    }

    return KawiAppInfo(
      appName: 'Kawi',
      appId: defaultAppId,
      version: version,
      buildNumber: buildNumber,
      osSummary:
          '${Platform.operatingSystem} ${Platform.operatingSystemVersion}',
      cpuCores: Platform.numberOfProcessors,
    );
  }
}

final kawiAppInfoProvider = FutureProvider<KawiAppInfo>((ref) {
  return KawiAppInfo.load();
});
