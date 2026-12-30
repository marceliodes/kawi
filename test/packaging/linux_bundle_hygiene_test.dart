import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Linux bundle hygiene and Wayland app_id', () {
    test(
      'CMake configures relocatable RUNPATHs and disables unused Linux JNI',
      () {
        final rootCmake = File('linux/CMakeLists.txt');
        expect(rootCmake.existsSync(), isTrue);
        final rootContent = rootCmake.readAsStringSync();

        expect(
          rootContent,
          contains('set(APPLICATION_ID "id.web.marcelio.kawi")'),
        );
        expect(rootContent, contains(r'set(CMAKE_INSTALL_RPATH "$ORIGIN")'));
        expect(rootContent, contains('set(CMAKE_BUILD_WITH_INSTALL_RPATH ON)'));
        expect(
          rootContent,
          contains('set(CMAKE_INSTALL_RPATH_USE_LINK_PATH OFF)'),
        );
        expect(
          rootContent,
          contains('add_link_options("-Wl,--enable-new-dtags")'),
        );
        expect(rootContent, contains(r'INSTALL_RPATH "$ORIGIN/lib"'));
        expect(
          rootContent,
          contains('set(CMAKE_DISABLE_FIND_PACKAGE_JNI TRUE)'),
        );
        expect(
          rootContent,
          isNot(contains(r'BUILD_RPATH "$ORIGIN:$ORIGIN/lib"')),
        );

        final ortCmake = File(
          'plugins/flutter_onnxruntime/linux/CMakeLists.txt',
        );
        expect(ortCmake.existsSync(), isTrue);
        final ortContent = ortCmake.readAsStringSync();
        expect(ortContent, contains(r'INSTALL_RPATH "$ORIGIN"'));
        expect(ortContent, contains('BUILD_WITH_INSTALL_RPATH ON'));
        expect(ortContent, contains('INSTALL_RPATH_USE_LINK_PATH OFF'));
        expect(ortContent, contains('-Wl,--enable-new-dtags'));

        final piperCmake = File('plugins/piper_tts/src/piper/CMakeLists.txt');
        expect(piperCmake.existsSync(), isTrue);
        final piperContent = piperCmake.readAsStringSync();
        expect(piperContent, contains(r'INSTALL_RPATH "$ORIGIN"'));
        expect(piperContent, contains('BUILD_WITH_INSTALL_RPATH ON'));
        expect(piperContent, contains('INSTALL_RPATH_USE_LINK_PATH OFF'));
        expect(piperContent, contains('-DCMAKE_SKIP_RPATH=ON'));
        expect(piperContent, contains('-Wl,--enable-new-dtags'));
        expect(
          piperContent,
          isNot(
            contains(
              r'APPEND PROPERTY BUILD_RPATH "${PIPER_ONNXRUNTIME_LIB_DIR}"',
            ),
          ),
        );
      },
    );

    test('tools/build_mupdf.sh embeds and checks exact \$ORIGIN RUNPATH', () {
      final script = File('tools/build_mupdf.sh');
      expect(script.existsSync(), isTrue);
      final content = script.readAsStringSync();

      expect(content, contains(r'-Wl,-rpath,\$$ORIGIN'));
      expect(content, contains('-Wl,--enable-new-dtags'));
      expect(content, contains('LC_ALL=C readelf -d'));
    });

    test('Wayland app_id matches desktop entry across runner, install.sh, and CI', () {
      final appCc = File('linux/runner/my_application.cc');
      expect(appCc.existsSync(), isTrue);
      final appContent = appCc.readAsStringSync();
      expect(
        RegExp(
          r'my_application_new\s*\(\)\s*\{[\s\S]*?g_set_prgname\(APPLICATION_ID\);',
        ).hasMatch(appContent),
        isTrue,
        reason: 'my_application_new() must call g_set_prgname(APPLICATION_ID)',
      );

      final desktopFile = File('linux/packaging/id.web.marcelio.kawi.desktop');
      expect(desktopFile.existsSync(), isTrue);
      final desktopContent = desktopFile.readAsStringSync();
      expect(desktopContent, contains('StartupWMClass=id.web.marcelio.kawi'));
      expect(desktopContent, contains('Icon=id.web.marcelio.kawi'));

      expect(
        File('linux/packaging/kawi.desktop').existsSync(),
        isFalse,
        reason:
            'Legacy kawi.desktop should be retired in favor of app_id basename',
      );

      final installSh = File('linux/packaging/install.sh');
      expect(installSh.existsSync(), isTrue);
      final installContent = installSh.readAsStringSync();
      expect(installContent, contains('id.web.marcelio.kawi'));
      expect(
        installContent,
        contains(
          r'DESKTOP_SRC="${SCRIPT_DIR}/share/applications/${APP_ID}.desktop"',
        ),
      );
      expect(
        installContent,
        contains(
          r'LEGACY_DESKTOP_DST="/usr/local/share/applications/kawi.desktop"',
        ),
      );

      final releaseYml = File('.github/workflows/release.yml');
      expect(releaseYml.existsSync(), isTrue);
      final workflowContent = releaseYml.readAsStringSync();
      expect(
        workflowContent,
        contains('bash ./scripts/verify_linux_bundle.sh'),
      );
      expect(
        workflowContent,
        contains('linux/packaging/id.web.marcelio.kawi.desktop'),
      );
      expect(workflowContent, isNot(contains('linux/packaging/kawi.desktop')));
      expect(workflowContent, contains('flutter analyze --fatal-infos'));
      expect(workflowContent, isNot(contains('--no-fatal-infos')));
    });

    test('verify_linux_bundle.sh validates layout, exact \$ORIGIN tokens, symlinks, and ldd', () async {
      final scriptFile = File('scripts/verify_linux_bundle.sh');
      expect(scriptFile.existsSync(), isTrue);

      final tempDir = Directory.systemTemp.createTempSync('kawi_linux_verify_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      final binDir = Directory('${tempDir.path}/mock_bin')..createSync();
      final mockReadelf = File('${binDir.path}/readelf')
        ..writeAsStringSync(r'''#!/usr/bin/env bash
TARGET="$2"
BASENAME="$(basename "$TARGET")"
MODE="${MOCK_MODE:-valid}"
case "$MODE:$BASENAME" in
  bad_rpath:libpiper.so)
    echo ' 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN:/home/builder/kawi/build]'
    ;;
  bad_github_rpath:libmupdf.so)
    echo ' 0x000000000000000f (RPATH) Library rpath: [$ORIGIN:/github/workspace/native]'
    ;;
  mangled_origin:libmupdf.so)
    echo ' 0x000000000000001d (RUNPATH) Library runpath: [RIGIN]'
    ;;
  escaped_origin:libmupdf.so)
    echo ' 0x000000000000001d (RUNPATH) Library runpath: [\$ORIGIN]'
    ;;
  missing_exe_origin:kawi)
    echo ' 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]'
    ;;
  missing_plugin_origin:libflutter_onnxruntime_plugin.so)
    echo ' 0x0000000000000001 (NEEDED) Shared library: [libonnxruntime.so.1]'
    ;;
  *:kawi)
    echo ' 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN/lib]'
    ;;
  *:libpiper.so|*:libmupdf.so|*:libflutter_onnxruntime_plugin.so|*:libonnxruntime.so.1.32.0|*:libflutter_linux_gtk.so)
    echo ' 0x000000000000001d (RUNPATH) Library runpath: [$ORIGIN]'
    ;;
  *)
    echo ' 0x0000000000000001 (NEEDED) Shared library: [libc.so.6]'
    ;;
esac
''');
      final mockLdd = File('${binDir.path}/ldd')
        ..writeAsStringSync(r'''#!/usr/bin/env bash
TARGET="$1"
BASENAME="$(basename "$TARGET")"
MODE="${MOCK_MODE:-valid}"
if [[ "$MODE" == "missing_dep" && "$BASENAME" == "libpiper.so" ]]; then
  echo '	libonnxruntime.so.1 => not found'
  exit 0
fi
echo '	libc.so.6 => /usr/lib/libc.so.6 (0x00007f0000000000)'
''');
      await Process.run('chmod', ['+x', mockReadelf.path, mockLdd.path]);

      Directory makeValidBundle(String name) {
        final bundle = Directory('${tempDir.path}/$name')..createSync();
        Directory('${bundle.path}/data/flutter_assets')
            .createSync(recursive: true);
        File('${bundle.path}/data/icudtl.dat').writeAsStringSync('icu');
        Directory('${bundle.path}/share/espeak-ng-data')
            .createSync(recursive: true);
        final lib = Directory('${bundle.path}/lib')..createSync();
        final exe = File('${bundle.path}/kawi')..writeAsStringSync('elf');
        Process.runSync('chmod', ['+x', exe.path]);

        for (final fileName in <String>[
          'libflutter_linux_gtk.so',
          'libmupdf.so',
          'libpiper.so',
          'libflutter_onnxruntime_plugin.so',
          'libonnxruntime.so.1.32.0',
          'libespeak-ng.so.1.52.0.1',
        ]) {
          File('${lib.path}/$fileName').writeAsStringSync('so');
        }
        Link('${lib.path}/libonnxruntime.so.1')
            .createSync('libonnxruntime.so.1.32.0');
        Link('${lib.path}/libonnxruntime.so').createSync('libonnxruntime.so.1');
        Link('${lib.path}/libespeak-ng.so.1')
            .createSync('libespeak-ng.so.1.52.0.1');
        Link('${lib.path}/libespeak-ng.so').createSync('libespeak-ng.so.1');
        Link('${bundle.path}/data/lib').createSync('../lib');
        return bundle;
      }

      Future<ProcessResult> runVerifier(
        String bundlePath, {
        String mode = 'valid',
      }) {
        return Process.run(
          'bash',
          [scriptFile.path, bundlePath],
          environment: {
            'PATH': '${binDir.path}:${Platform.environment['PATH'] ?? ''}',
            'MOCK_MODE': mode,
          },
        );
      }

      // 1) Valid bundle passes
      final validBundle = makeValidBundle('valid');
      final validRes = await runVerifier(validBundle.path);
      expect(
        validRes.exitCode,
        equals(0),
        reason: 'Expected valid bundle to pass, stderr: ${validRes.stderr}',
      );

      // 2) Missing required file fails
      final missingFileBundle = makeValidBundle('missing_file');
      File('${missingFileBundle.path}/lib/libpiper.so').deleteSync();
      final missingFileRes = await runVerifier(missingFileBundle.path);
      expect(missingFileRes.exitCode, isNonZero);
      expect(missingFileRes.stderr.toString(), contains('libpiper.so'));

      // 3) Hardcoded /home/ build path fails
      final badRpathRes = await runVerifier(
        validBundle.path,
        mode: 'bad_rpath',
      );
      expect(badRpathRes.exitCode, isNonZero);
      expect(
        badRpathRes.stderr.toString(),
        contains('/home/builder/kawi/build'),
      );

      // 4) Hardcoded /github/ build path fails
      final badGhRes = await runVerifier(
        validBundle.path,
        mode: 'bad_github_rpath',
      );
      expect(badGhRes.exitCode, isNonZero);
      expect(badGhRes.stderr.toString(), contains('/github/workspace/native'));

      // 5) Mangled "RIGIN" token fails
      final mangledRes = await runVerifier(
        validBundle.path,
        mode: 'mangled_origin',
      );
      expect(mangledRes.exitCode, isNonZero);
      expect(mangledRes.stderr.toString(), contains('RIGIN'));

      // 6) Escaped "\$ORIGIN" literal fails
      final escapedRes = await runVerifier(
        validBundle.path,
        mode: 'escaped_origin',
      );
      expect(escapedRes.exitCode, isNonZero);
      expect(escapedRes.stderr.toString(), contains(r'\$ORIGIN'));

      // 7) Missing $ORIGIN/lib on kawi fails
      final missingExeOriginRes = await runVerifier(
        validBundle.path,
        mode: 'missing_exe_origin',
      );
      expect(missingExeOriginRes.exitCode, isNonZero);
      expect(missingExeOriginRes.stderr.toString(), contains(r'$ORIGIN/lib'));

      // 8) Missing $ORIGIN on plugin .so fails
      final missingPluginOriginRes = await runVerifier(
        validBundle.path,
        mode: 'missing_plugin_origin',
      );
      expect(missingPluginOriginRes.exitCode, isNonZero);
      expect(
        missingPluginOriginRes.stderr.toString(),
        contains('libflutter_onnxruntime_plugin.so'),
      );

      // 9) ldd "=> not found" fails
      final missingDepRes = await runVerifier(
        validBundle.path,
        mode: 'missing_dep',
      );
      expect(missingDepRes.exitCode, isNonZero);
      expect(missingDepRes.stderr.toString(), contains('=> not found'));

      // 10) Dangling symlink in lib/ fails
      final danglingBundle = makeValidBundle('dangling');
      Link('${danglingBundle.path}/lib/libstale.so')
          .createSync('nonexistent.so');
      final danglingRes = await runVerifier(danglingBundle.path);
      expect(danglingRes.exitCode, isNonZero);
      expect(danglingRes.stderr.toString(), contains('Dangling symlink'));

      // 11) Absolute symlink in lib/ fails
      final absLinkBundle = makeValidBundle('abs_link');
      Link('${absLinkBundle.path}/lib/libabs.so')
          .createSync('/usr/lib/libc.so.6');
      final absLinkRes = await runVerifier(absLinkBundle.path);
      expect(absLinkRes.exitCode, isNonZero);
      expect(absLinkRes.stderr.toString(), contains('Absolute symlink'));
    }, skip: Platform.isWindows);
  });
}
