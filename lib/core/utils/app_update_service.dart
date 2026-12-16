import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

/// Target platform used to match GitHub Release assets.
enum UpdatePlatform {
  android,
  windows,
  linux,
  other;

  static UpdatePlatform current() {
    if (Platform.isAndroid) return UpdatePlatform.android;
    if (Platform.isWindows) return UpdatePlatform.windows;
    if (Platform.isLinux) return UpdatePlatform.linux;
    return UpdatePlatform.other;
  }
}

/// Minimal representation of a GitHub Release downloadable asset.
class ReleaseAsset {
  const ReleaseAsset({required this.name, required this.downloadUrl});

  final String name;
  final String downloadUrl;
}

/// Parsed semantic version supporting optional `v` prefix, `+build`, and `-prerelease`.
class ParsedSemVer implements Comparable<ParsedSemVer> {
  const ParsedSemVer({
    required this.major,
    required this.minor,
    required this.patch,
    this.prerelease = const [],
  });

  final int major;
  final int minor;
  final int patch;
  final List<String> prerelease;

  bool get isPrerelease => prerelease.isNotEmpty;

  String get normalized => prerelease.isEmpty
      ? '$major.$minor.$patch'
      : '$major.$minor.$patch-${prerelease.join('.')}';

  /// Parses [raw] into a [ParsedSemVer], returning `null` if malformed.
  static ParsedSemVer? tryParse(String raw) {
    var trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
      trimmed = trimmed.substring(1).trim();
    }
    if (trimmed.isEmpty) return null;

    // Strip build metadata (+build) before comparing precedence.
    final plusIndex = trimmed.indexOf('+');
    if (plusIndex != -1) {
      trimmed = trimmed.substring(0, plusIndex);
    }

    var corePart = trimmed;
    var prereleaseParts = const <String>[];
    final dashIndex = trimmed.indexOf('-');
    if (dashIndex != -1) {
      corePart = trimmed.substring(0, dashIndex);
      final preRaw = trimmed.substring(dashIndex + 1);
      if (preRaw.isEmpty) return null;
      prereleaseParts = preRaw.split('.');
      if (prereleaseParts.any((p) => p.isEmpty)) return null;
    }

    final segments = corePart.split('.');
    if (segments.length < 2 || segments.length > 3) return null;

    final major = _parseNonNegativeInt(segments[0]);
    final minor = _parseNonNegativeInt(segments[1]);
    final patch = segments.length == 3 ? _parseNonNegativeInt(segments[2]) : 0;
    if (major == null || minor == null || patch == null) return null;

    return ParsedSemVer(
      major: major,
      minor: minor,
      patch: patch,
      prerelease: prereleaseParts,
    );
  }

  static int? _parseNonNegativeInt(String value) {
    if (value.isEmpty || !RegExp(r'^\d+$').hasMatch(value)) return null;
    return int.tryParse(value);
  }

  @override
  int compareTo(ParsedSemVer other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    if (patch != other.patch) return patch.compareTo(other.patch);

    // Stable release has higher precedence than prerelease of same core version.
    if (prerelease.isEmpty && other.prerelease.isEmpty) return 0;
    if (prerelease.isEmpty) return 1;
    if (other.prerelease.isEmpty) return -1;

    final minLen = prerelease.length < other.prerelease.length
        ? prerelease.length
        : other.prerelease.length;
    for (var i = 0; i < minLen; i++) {
      final a = prerelease[i];
      final b = other.prerelease[i];
      final aInt = _parseNonNegativeInt(a);
      final bInt = _parseNonNegativeInt(b);
      if (aInt != null && bInt != null) {
        if (aInt != bInt) return aInt.compareTo(bInt);
      } else if (aInt != null) {
        // Numeric identifiers have lower precedence than non-numeric ones.
        return -1;
      } else if (bInt != null) {
        return 1;
      } else {
        final cmp = a.compareTo(b);
        if (cmp != 0) return cmp;
      }
    }
    return prerelease.length.compareTo(other.prerelease.length);
  }
}

/// Result of a manual update check against GitHub Releases.
sealed class UpdateCheckResult {
  const UpdateCheckResult();
}

final class UpdateUpToDate extends UpdateCheckResult {
  const UpdateUpToDate({
    required this.currentVersion,
    required this.latestVersion,
  });

  final String currentVersion;
  final String latestVersion;
}

final class UpdateAvailable extends UpdateCheckResult {
  const UpdateAvailable({
    required this.currentVersion,
    required this.latestVersion,
    required this.downloadUrl,
    required this.releaseNotesUrl,
  });

  final String currentVersion;
  final String latestVersion;
  final String downloadUrl;
  final String releaseNotesUrl;
}

final class UpdateCheckError extends UpdateCheckResult {
  const UpdateCheckError({required this.message});

  final String message;
}

/// Pure-Dart service for manually checking GitHub Releases for a newer Kawi build.
class AppUpdateService {
  AppUpdateService({http.Client? client, UpdatePlatform? platform})
    : _injectedClient = client,
      _injectedPlatform = platform;

  static const String latestReleaseApiUrl =
      'https://api.github.com/repos/marceliodes/kawi/releases/latest';
  static const String fallbackDownloadUrl =
      'https://kawi.marcelio.web.id/download.html';
  static const String fallbackReleaseNotesUrl =
      'https://github.com/marceliodes/kawi/releases';
  static const Duration requestTimeout = Duration(seconds: 8);

  final http.Client? _injectedClient;
  final UpdatePlatform? _injectedPlatform;

  /// Returns `true` if [candidateVersion] is strictly newer than [currentVersion],
  /// `false` if equal/older, or `null` if either string is malformed.
  static bool? isNewerVersion({
    required String currentVersion,
    required String candidateVersion,
  }) {
    final current = ParsedSemVer.tryParse(currentVersion);
    final candidate = ParsedSemVer.tryParse(candidateVersion);
    if (current == null || candidate == null) return null;
    return candidate.compareTo(current) > 0;
  }

  /// Selects the direct download URL for [platform] from [assets], falling back
  /// to [fallbackDownloadUrl] if no matching asset is present.
  static String selectDownloadUrl({
    required List<ReleaseAsset> assets,
    required UpdatePlatform platform,
  }) {
    final suffixes = switch (platform) {
      UpdatePlatform.android => const ['-android-arm64.apk', '.apk'],
      UpdatePlatform.windows => const ['-windows-x64.zip', '.zip'],
      UpdatePlatform.linux => const ['-linux-x64.AppImage', '.AppImage'],
      UpdatePlatform.other => const <String>[],
    };

    for (final suffix in suffixes) {
      final lowerSuffix = suffix.toLowerCase();
      for (final asset in assets) {
        if (asset.name.trim().toLowerCase().endsWith(lowerSuffix) &&
            _isHttpUrl(asset.downloadUrl)) {
          return asset.downloadUrl.trim();
        }
      }
    }
    return fallbackDownloadUrl;
  }

  static bool _isHttpUrl(String raw) {
    final uri = Uri.tryParse(raw.trim());
    return uri != null && (uri.scheme == 'http' || uri.scheme == 'https');
  }

  /// Fetches the latest GitHub release and compares it against [currentVersion].
  Future<UpdateCheckResult> checkForUpdates({
    required String currentVersion,
  }) async {
    final client = _injectedClient ?? http.Client();
    final ownsClient = _injectedClient == null;
    try {
      final response = await client
          .get(
            Uri.parse(latestReleaseApiUrl),
            headers: {
              'Accept': 'application/vnd.github+json',
              'User-Agent': 'Kawi/$currentVersion',
            },
          )
          .timeout(requestTimeout);

      if (response.statusCode == 404) {
        return const UpdateCheckError(
          message: 'No published releases found yet.',
        );
      }
      if (response.statusCode == 403 || response.statusCode == 429) {
        return const UpdateCheckError(
          message: 'GitHub rate limit reached. Please try again later.',
        );
      }
      if (response.statusCode != 200) {
        return UpdateCheckError(
          message: 'Update check failed (HTTP ${response.statusCode}).',
        );
      }

      final decoded = jsonDecode(response.body);
      if (decoded is! Map<String, dynamic>) {
        return const UpdateCheckError(
          message: 'Unexpected response from GitHub Releases.',
        );
      }

      final tagName = decoded['tag_name']?.toString().trim() ?? '';
      final parsedLatest = ParsedSemVer.tryParse(tagName);
      final isNewer = isNewerVersion(
        currentVersion: currentVersion,
        candidateVersion: tagName,
      );
      if (parsedLatest == null || isNewer == null) {
        return const UpdateCheckError(
          message: 'Could not read version info from the latest release.',
        );
      }

      final parsedCurrent = ParsedSemVer.tryParse(currentVersion);
      final normalizedCurrent = parsedCurrent?.normalized ?? currentVersion;
      final normalizedLatest = parsedLatest.normalized;

      if (!isNewer) {
        return UpdateUpToDate(
          currentVersion: normalizedCurrent,
          latestVersion: normalizedLatest,
        );
      }

      final rawAssets = decoded['assets'];
      final assets = <ReleaseAsset>[];
      if (rawAssets is List) {
        for (final item in rawAssets) {
          if (item is Map<String, dynamic>) {
            final name = item['name']?.toString() ?? '';
            final url = item['browser_download_url']?.toString() ?? '';
            if (name.isNotEmpty && url.isNotEmpty) {
              assets.add(ReleaseAsset(name: name, downloadUrl: url));
            }
          }
        }
      }

      final rawHtmlUrl = decoded['html_url']?.toString().trim() ?? '';
      final releaseNotesUrl = _isHttpUrl(rawHtmlUrl)
          ? rawHtmlUrl
          : fallbackReleaseNotesUrl;

      final downloadUrl = selectDownloadUrl(
        assets: assets,
        platform: _injectedPlatform ?? UpdatePlatform.current(),
      );

      return UpdateAvailable(
        currentVersion: normalizedCurrent,
        latestVersion: normalizedLatest,
        downloadUrl: downloadUrl,
        releaseNotesUrl: releaseNotesUrl,
      );
    } on TimeoutException {
      return const UpdateCheckError(
        message: 'Update check timed out. Check your connection and try again.',
      );
    } on SocketException {
      return const UpdateCheckError(
        message: 'You appear to be offline. Unable to check for updates.',
      );
    } on http.ClientException {
      return const UpdateCheckError(
        message: 'Network error while checking for updates.',
      );
    } on FormatException {
      return const UpdateCheckError(
        message: 'Unexpected response from GitHub Releases.',
      );
    } catch (_) {
      return const UpdateCheckError(
        message: 'Unable to check for updates right now.',
      );
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }
}
