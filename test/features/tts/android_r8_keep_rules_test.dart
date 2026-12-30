import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('Android R8 keep rules for Kokoro TTS / ONNX Runtime', () {
    const ortKeepRule = '-keep class ai.onnxruntime.** { *; }';
    const pluginKeepRule =
        '-keep class com.masicai.flutteronnxruntime.FlutterOnnxruntimePlugin '
        '{ *; }';

    test('app and vendored plugin rule files declare required keep rules', () {
      final ruleFiles = <String>[
        'android/app/proguard-rules.pro',
        'plugins/flutter_onnxruntime/android/consumer-rules.pro',
      ];

      for (final relativePath in ruleFiles) {
        final file = File(relativePath);
        expect(file.existsSync(), isTrue, reason: '$relativePath must exist');
        final content = file.readAsStringSync();
        expect(
          content,
          contains(ortKeepRule),
          reason: '$relativePath must keep ai.onnxruntime.**',
        );
        expect(
          content,
          contains(pluginKeepRule),
          reason: '$relativePath must keep FlutterOnnxruntimePlugin',
        );
      }
    });

    test(
      'android/app/build.gradle.kts wires release proguardFiles for AGP 9',
      () {
        final gradleFile = File('android/app/build.gradle.kts');
        expect(gradleFile.existsSync(), isTrue);
        final content = gradleFile.readAsStringSync();

        expect(
          content,
          contains('getDefaultProguardFile("proguard-android-optimize.txt")'),
        );
        expect(content, contains('"proguard-rules.pro"'));
        expect(content, isNot(contains('"proguard-android.txt"')));
        expect(content, isNot(contains("'proguard-android.txt'")));
        expect(
          RegExp(
            r'buildTypes\s*\{[\s\S]*?release\s*\{[\s\S]*?proguardFiles\s*\(',
          ).hasMatch(content),
          isTrue,
          reason: 'buildTypes.release must invoke proguardFiles(...)',
        );
      },
    );

    test('flutter_onnxruntime build.gradle declares consumerProguardFiles', () {
      final gradleFile = File(
        'plugins/flutter_onnxruntime/android/build.gradle',
      );
      expect(gradleFile.existsSync(), isTrue);
      final content = gradleFile.readAsStringSync();

      expect(
        RegExp(
          r'defaultConfig\s*\{[\s\S]*?consumerProguardFiles\s+"consumer-rules\.pro"',
        ).hasMatch(content),
        isTrue,
        reason: 'defaultConfig must wire consumerProguardFiles "consumer-rules.pro"',
      );
    });

    test('release workflow invokes verify_android_r8_mapping.sh via bash', () {
      final workflowFile = File('.github/workflows/release.yml');
      expect(workflowFile.existsSync(), isTrue);
      final content = workflowFile.readAsStringSync();

      expect(content, contains('bash ./scripts/verify_android_r8_mapping.sh'));
    });

    test('verify_android_r8_mapping.sh validates valid, synthesized, and broken R8 outputs', () async {
      final scriptFile = File('scripts/verify_android_r8_mapping.sh');
      expect(scriptFile.existsSync(), isTrue);

      final tempDir = Directory.systemTemp.createTempSync('kawi_r8_verify_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      Future<ProcessResult> runScript(String mappingPath) {
        return Process.run('bash', [scriptFile.path, mappingPath]);
      }

      void writeValidDiagnostics(Directory dir) {
        File('${dir.path}/configuration.txt')
            .writeAsStringSync('-keep class ai.onnxruntime.** { *; }\n');
        // Include >128 KB of trailing seed entries (matching real AGP 9.1.1
        // seeds.txt size) plus CRLF/trailing-colon variants to guard against
        // pipefail/SIGPIPE regressions.
        final seedPadding = List.filled(
          4000,
          'com.example.generated.SomeKeptClassName',
        );
        File('${dir.path}/seeds.txt').writeAsStringSync(
          [
            'ai.onnxruntime.TensorInfo',
            'ai.onnxruntime.OnnxTensor:',
            '  ai.onnxruntime.OrtSession  \r',
            'ai.onnxruntime.NodeInfo',
            'ai.onnxruntime.OrtException',
            ...seedPadding,
          ].join('\n'),
        );
        File('${dir.path}/usage.txt').writeAsStringSync(
          [
            'com.example.UnusedHelper',
            'ai.onnxruntime.Foo\$\$ExternalSyntheticLambda0',
            'ai.onnxruntime.OrtSession-IA',
            'ai.onnxruntime.OrtSession-CC',
          ].join('\n'),
        );
      }

      // 1) Valid mapping + synthesized helpers + inlined external frame passes.
      final validDir = Directory('${tempDir.path}/valid')..createSync();
      writeValidDiagnostics(validDir);
      final validMapping = File('${validDir.path}/mapping.txt')
        ..writeAsStringSync('''
# compiler: R8
ai.onnxruntime.TensorInfo -> ai.onnxruntime.TensorInfo:
# {"id":"sourceFile","fileName":"TensorInfo.java"}
    long[] shape -> shape
    1:1:void java.util.Objects.requireNonNull(java.lang.Object):50:50 -> <init>
    1:1:void <init>(long[],int):10:10 -> <init>
    1:1:long[] getShape():20:20 -> getShape
    1:1:void lambda\$init\$0():30:30 -> a
    # {"id":"com.android.tools.r8.synthesized"}
ai.onnxruntime.TensorInfo\$\$ExternalSyntheticLambda0 -> ai.onnxruntime.a:
    1:1:void apply():1:1 -> a
ai.onnxruntime.SynthesizedAfterHeader -> ai.onnxruntime.b:
# {"id":"sourceFile","fileName":"R8\$\$SyntheticClass"}
# {"id":"com.android.tools.r8.synthesized"}
    1:1:void run():1:1 -> a
# {"id":"com.android.tools.r8.synthesized"}
ai.onnxruntime.SynthesizedBeforeHeader -> ai.onnxruntime.c:
    1:1:void call():1:1 -> a
''');
      final validResult = await runScript(validMapping.path);
      expect(
        validResult.exitCode,
        equals(0),
        reason: 'Expected pass, got stderr: ${validResult.stderr}',
      );

      // 2) Obfuscated ai.onnxruntime.TensorInfo class fails even immediately
      //    after an ExternalSynthetic class carrying a synthesized comment.
      final renamedClassDir = Directory('${tempDir.path}/renamed_class')
        ..createSync();
      final renamedClassMapping = File('${renamedClassDir.path}/mapping.txt')
        ..writeAsStringSync('''
ai.onnxruntime.Helper\$\$ExternalSyntheticLambda0 -> ai.onnxruntime.z:
# {"id":"com.android.tools.r8.synthesized"}
    1:1:void apply():1:1 -> a
ai.onnxruntime.TensorInfo -> a.b.c:
    long[] shape -> shape
''');
      final renamedClassResult = await runScript(renamedClassMapping.path);
      expect(renamedClassResult.exitCode, isNonZero);
      expect(
        renamedClassResult.stderr.toString(),
        contains('ai.onnxruntime.TensorInfo'),
      );

      // 3) Obfuscated member inside kept ai.onnxruntime.TensorInfo fails.
      final renamedMemberDir = Directory('${tempDir.path}/renamed_member')
        ..createSync();
      final renamedMemberMapping = File('${renamedMemberDir.path}/mapping.txt')
        ..writeAsStringSync('''
ai.onnxruntime.TensorInfo -> ai.onnxruntime.TensorInfo:
    1:1:long[] getShape():20:20 -> a
''');
      final renamedMemberResult = await runScript(renamedMemberMapping.path);
      expect(renamedMemberResult.exitCode, isNonZero);
      expect(renamedMemberResult.stderr.toString(), contains('getShape'));

      // 4) Stripped ai.onnxruntime.TensorInfo in usage.txt fails.
      final strippedDir = Directory('${tempDir.path}/stripped')..createSync();
      writeValidDiagnostics(strippedDir);
      File('${strippedDir.path}/usage.txt')
          .writeAsStringSync('ai.onnxruntime.TensorInfo\n');
      final strippedMapping = File('${strippedDir.path}/mapping.txt')
        ..writeAsStringSync(
          'ai.onnxruntime.OrtSession -> ai.onnxruntime.OrtSession:\n',
        );
      final strippedResult = await runScript(strippedMapping.path);
      expect(strippedResult.exitCode, isNonZero);
      expect(
        strippedResult.stderr.toString(),
        contains('ai.onnxruntime.TensorInfo'),
      );

      // 5) Missing core JNI class in seeds.txt fails.
      final missingSeedDir = Directory('${tempDir.path}/missing_seed')
        ..createSync();
      writeValidDiagnostics(missingSeedDir);
      File('${missingSeedDir.path}/seeds.txt')
          .writeAsStringSync('ai.onnxruntime.OrtSession\n');
      final missingSeedMapping = File('${missingSeedDir.path}/mapping.txt')
        ..writeAsStringSync(
          'ai.onnxruntime.OrtSession -> ai.onnxruntime.OrtSession:\n',
        );
      final missingSeedResult = await runScript(missingSeedMapping.path);
      expect(missingSeedResult.exitCode, isNonZero);
      expect(
        missingSeedResult.stderr.toString(),
        contains('ai.onnxruntime.TensorInfo'),
      );
    }, skip: Platform.isWindows);
  });

  group('AGP 9 built-in Kotlin & vendored flutter_kokoro_tts guardrails', () {
    test('android/gradle.properties enables builtInKotlin and keeps newDsl=false', () {
      final propsFile = File('android/gradle.properties');
      expect(propsFile.existsSync(), isTrue);
      final lines = propsFile
          .readAsLinesSync()
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty && !line.startsWith('#'))
          .toList();

      expect(lines, contains('android.builtInKotlin=true'));
      expect(lines, isNot(contains('android.builtInKotlin=false')));
      expect(lines, contains('android.newDsl=false'));
    });

    test('android/settings.gradle.kts pins KGP 2.4.20 with apply false', () {
      final settingsFile = File('android/settings.gradle.kts');
      expect(settingsFile.existsSync(), isTrue);
      final content = settingsFile.readAsStringSync();

      expect(
        content,
        contains(
          'id("org.jetbrains.kotlin.android") version "2.4.20" apply false',
        ),
      );
    });

    test('vendored flutter_kokoro_tts is FFI-only without legacy KGP', () {
      final pubspecFile = File('plugins/flutter_kokoro_tts/pubspec.yaml');
      expect(pubspecFile.existsSync(), isTrue);
      final pubspec = pubspecFile.readAsStringSync();

      expect(pubspec, contains('ffiPlugin: true'));
      expect(pubspec, isNot(contains('pluginClass: FlutterKokoroTtsPlugin')));
      expect(pubspec, contains('assets/espeak_ng_data.zip'));

      final assetFile = File(
        'plugins/flutter_kokoro_tts/assets/espeak_ng_data.zip',
      );
      expect(assetFile.existsSync(), isTrue);

      final gradleFile = File('plugins/flutter_kokoro_tts/android/build.gradle');
      expect(gradleFile.existsSync(), isTrue);
      final gradle = gradleFile.readAsStringSync();

      expect(gradle, contains('apply plugin: "com.android.library"'));
      expect(gradle, isNot(contains('kotlin-android')));
      expect(gradle, isNot(contains('org.jetbrains.kotlin.android')));
      expect(gradle, isNot(contains('kotlinOptions')));
      expect(gradle, contains('abiFilters("arm64-v8a")'));
      expect(gradle, contains('"-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON"'));

      final kotlinDir = Directory(
        'plugins/flutter_kokoro_tts/android/src/main/kotlin',
      );
      expect(kotlinDir.existsSync(), isFalse);
      expect(
        File('plugins/flutter_kokoro_tts/android/src/main/CMakeLists.txt')
            .existsSync(),
        isTrue,
      );
      expect(
        File('plugins/flutter_kokoro_tts/android/src/main/config.h')
            .existsSync(),
        isTrue,
      );
    });

    test('root pubspec wires vendored flutter_kokoro_tts path dependency', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(
        pubspec,
        contains(
          'flutter_kokoro_tts:\n    path: plugins/flutter_kokoro_tts',
        ),
      );
    });
  });

  group('Android APK arm64-v8a ABI packaging guardrails', () {
    const requiredArm64Libs = <String>[
      'lib/arm64-v8a/libapp.so',
      'lib/arm64-v8a/libflutter.so',
      'lib/arm64-v8a/libmupdf.so',
      'lib/arm64-v8a/libonnxruntime.so',
      'lib/arm64-v8a/libonnxruntime4j_jni.so',
      'lib/arm64-v8a/libpiper.so',
      'lib/arm64-v8a/libespeak-ng.so',
      'lib/arm64-v8a/libsqlite3.so',
      'lib/arm64-v8a/libdartjni.so',
    ];

    test('android/app/build.gradle.kts restricts defaultConfig abiFilters to arm64-v8a with split-per-abi guard', () {
      final gradleFile = File('android/app/build.gradle.kts');
      expect(gradleFile.existsSync(), isTrue);
      final content = gradleFile.readAsStringSync();

      expect(content, contains('findProperty("split-per-abi")'));
      expect(content, contains('if (!isSplitPerAbi)'));
      expect(
        RegExp(
          r'defaultConfig\s*\{[\s\S]*?if\s*\(!isSplitPerAbi\)\s*\{[\s\S]*?ndk\s*\{[\s\S]*?abiFilters\.clear\(\)[\s\S]*?abiFilters\.add\("arm64-v8a"\)',
        ).hasMatch(content),
        isTrue,
        reason:
            'defaultConfig must override Flutter default abiFilters with arm64-v8a when split-per-abi is false',
      );
    });

    test('flutter_kokoro_tts drops unused ANDROID_STL=c++_shared while preserving 16 KB page alignment and arm64-v8a abiFilters', () {
      final gradleFile = File('plugins/flutter_kokoro_tts/android/build.gradle');
      expect(gradleFile.existsSync(), isTrue);
      final content = gradleFile.readAsStringSync();

      expect(content, isNot(contains('ANDROID_STL=c++_shared')));
      expect(content, contains('"-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON"'));
      expect(content, contains('abiFilters("arm64-v8a")'));
    });

    test('release workflow invokes verify_android_apk_abis.sh after verify_android_r8_mapping.sh', () {
      final workflowFile = File('.github/workflows/release.yml');
      expect(workflowFile.existsSync(), isTrue);
      final content = workflowFile.readAsStringSync();

      final r8Idx = content.indexOf('bash ./scripts/verify_android_r8_mapping.sh');
      final abiIdx = content.indexOf('bash ./scripts/verify_android_apk_abis.sh');
      expect(r8Idx, isNonNegative);
      expect(abiIdx, greaterThan(r8Idx));
    });

    test('verify_android_apk_abis.sh validates valid, leaked-ABI, missing-lib, and libc++_shared APKs', () async {
      final scriptFile = File('scripts/verify_android_apk_abis.sh');
      expect(scriptFile.existsSync(), isTrue);

      final tempDir = Directory.systemTemp.createTempSync('kawi_abi_verify_');
      addTearDown(() {
        if (tempDir.existsSync()) {
          tempDir.deleteSync(recursive: true);
        }
      });

      File writeSyntheticApk(String name, List<String> entries) {
        final archive = Archive();
        // Add a non-lib entry to mimic real APK layout.
        archive.addFile(ArchiveFile('AndroidManifest.xml', 4, [1, 2, 3, 4]));
        for (final path in entries) {
          archive.addFile(ArchiveFile(path, 1, [0]));
        }
        final encoded = ZipEncoder().encode(archive);
        final file = File('${tempDir.path}/$name')..writeAsBytesSync(encoded);
        return file;
      }

      Future<ProcessResult> runScript(File apk) {
        return Process.run('bash', [scriptFile.path, apk.path]);
      }

      // 1) Valid arm64-v8a-only APK passes.
      final validApk = writeSyntheticApk('valid.apk', requiredArm64Libs);
      final validResult = await runScript(validApk);
      expect(
        validResult.exitCode,
        equals(0),
        reason: 'Expected pass, got stderr: ${validResult.stderr}',
      );
      expect(
        validResult.stdout.toString(),
        contains('9 arm64-v8a libraries verified'),
      );

      // 2) Leaked armeabi-v7a library fails and names it.
      final leakedArm32 = writeSyntheticApk('leaked_arm32.apk', [
        ...requiredArm64Libs,
        'lib/armeabi-v7a/libonnxruntime.so',
      ]);
      final arm32Result = await runScript(leakedArm32);
      expect(arm32Result.exitCode, isNonZero);
      expect(
        arm32Result.stderr.toString(),
        contains('lib/armeabi-v7a/libonnxruntime.so'),
      );

      // 3) Leaked x86_64 library fails and names it.
      final leakedX64 = writeSyntheticApk('leaked_x64.apk', [
        ...requiredArm64Libs,
        'lib/x86_64/libdartjni.so',
      ]);
      final x64Result = await runScript(leakedX64);
      expect(x64Result.exitCode, isNonZero);
      expect(
        x64Result.stderr.toString(),
        contains('lib/x86_64/libdartjni.so'),
      );

      // 4) Missing required library fails and names it.
      final missingLib = writeSyntheticApk(
        'missing_mupdf.apk',
        requiredArm64Libs.where((e) => !e.endsWith('libmupdf.so')).toList(),
      );
      final missingResult = await runScript(missingLib);
      expect(missingResult.exitCode, isNonZero);
      expect(
        missingResult.stderr.toString(),
        contains('lib/arm64-v8a/libmupdf.so'),
      );

      // 5) Unused libc++_shared.so fails and names it.
      final withCppShared = writeSyntheticApk('with_cpp_shared.apk', [
        ...requiredArm64Libs,
        'lib/arm64-v8a/libc++_shared.so',
      ]);
      final cppResult = await runScript(withCppShared);
      expect(cppResult.exitCode, isNonZero);
      expect(
        cppResult.stderr.toString(),
        contains('lib/arm64-v8a/libc++_shared.so'),
      );
    }, skip: Platform.isWindows);
  });
}
