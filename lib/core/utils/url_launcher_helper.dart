import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// Opens external HTTP/HTTPS URLs reliably across Android and desktop platforms.
abstract final class UrlLauncherHelper {
  static Future<bool> openExternalUrl(
    String url, {
    BuildContext? context,
  }) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
      return false;
    }

    try {
      final launched = await launchUrl(
        uri,
        mode: LaunchMode.externalApplication,
      );
      if (launched) return true;
    } catch (_) {
      // Fall through to desktop process fallback below.
    }

    if (await _openWithDesktopProcess(uri.toString())) {
      return true;
    }

    if (context != null && context.mounted) {
      await Clipboard.setData(ClipboardData(text: uri.toString()));
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Could not open browser. Link copied to clipboard.'),
          ),
        );
      }
    }
    return false;
  }

  static Future<bool> _openWithDesktopProcess(String url) async {
    try {
      if (Platform.isLinux) {
        final result = await Process.run('xdg-open', [url]);
        return result.exitCode == 0;
      } else if (Platform.isMacOS) {
        final result = await Process.run('open', [url]);
        return result.exitCode == 0;
      } else if (Platform.isWindows) {
        final result = await Process.run('cmd', ['/c', 'start', '', url]);
        return result.exitCode == 0;
      }
    } catch (_) {}
    return false;
  }
}
