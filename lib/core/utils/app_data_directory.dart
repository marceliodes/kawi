import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// Resolves the base persistent data directory for Kawi.
///
/// Tries [getApplicationDocumentsDirectory] first to preserve existing paths
/// (`<docs>/kawi/...`, `<docs>/kokoro/...`) for configured systems.
///
/// On minimal Linux setups without `xdg-user-dirs` configured (e.g. Arch +
/// Hyprland), [getApplicationDocumentsDirectory] throws
/// [MissingPlatformDirectoryException]; in that case this falls back to
/// [getApplicationSupportDirectory], or `$XDG_DATA_HOME/kawi` /
/// `$HOME/.local/share/kawi` if support directory resolution also fails (for
/// instance inside a background isolate), creating the directory if needed.
Future<Directory> getKawiDataDirectory({
  @visibleForTesting Future<Directory> Function()? documentsDirProvider,
  @visibleForTesting Future<Directory> Function()? supportDirProvider,
  @visibleForTesting Map<String, String>? environment,
  @visibleForTesting bool? isLinuxOverride,
}) async {
  final getDocsDir = documentsDirProvider ?? getApplicationDocumentsDirectory;
  final getSupportDir = supportDirProvider ?? getApplicationSupportDirectory;
  final env = environment ?? Platform.environment;
  final isLinux = isLinuxOverride ?? Platform.isLinux;

  try {
    final dir = await getDocsDir();
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  } on MissingPlatformDirectoryException {
    if (!isLinux) rethrow;
    return _resolveLinuxFallbackDirectory(
      supportDirProvider: getSupportDir,
      environment: env,
    );
  } on MissingPluginException {
    if (!isLinux) rethrow;
    return _resolveLinuxFallbackDirectory(
      supportDirProvider: getSupportDir,
      environment: env,
    );
  }
}

Future<Directory> _resolveLinuxFallbackDirectory({
  required Future<Directory> Function() supportDirProvider,
  required Map<String, String> environment,
}) async {
  Directory fallback;
  try {
    fallback = await supportDirProvider();
  } on MissingPlatformDirectoryException {
    fallback = _resolveXdgFallbackDirectory(environment);
  } on MissingPluginException {
    fallback = _resolveXdgFallbackDirectory(environment);
  }

  if (!fallback.existsSync()) {
    await fallback.create(recursive: true);
  }
  return fallback;
}

Directory _resolveXdgFallbackDirectory(Map<String, String> environment) {
  final xdgDataHome = environment['XDG_DATA_HOME']?.trim();
  if (xdgDataHome != null && xdgDataHome.isNotEmpty) {
    return Directory(p.join(xdgDataHome, 'kawi'));
  }

  final home = environment['HOME']?.trim();
  if (home != null && home.isNotEmpty) {
    return Directory(p.join(home, '.local', 'share', 'kawi'));
  }

  throw MissingPlatformDirectoryException(
    'Unable to determine Kawi Linux data directory: neither Documents, Application Support, XDG_DATA_HOME, nor HOME is configured.',
  );
}
