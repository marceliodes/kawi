import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kawi/core/utils/app_info_service.dart';

void main() {
  test('KawiAppInfo fallback version and build number match pubspec.yaml', () {
    final pubspecFile = File('pubspec.yaml');
    expect(pubspecFile.existsSync(), isTrue);

    final match = RegExp(
      r'^version:\s*([^\s#]+)',
      multiLine: true,
    ).firstMatch(pubspecFile.readAsStringSync());
    expect(match, isNotNull, reason: 'pubspec.yaml must declare a version');

    final rawVersion = match!.group(1)!;
    final parts = rawVersion.split('+');
    final expectedVersion = parts[0];
    final expectedBuildNumber = parts.length > 1 ? parts[1] : '';

    expect(KawiAppInfo.fallbackVersion, expectedVersion);
    expect(KawiAppInfo.fallbackBuildNumber, expectedBuildNumber);
  });
}
