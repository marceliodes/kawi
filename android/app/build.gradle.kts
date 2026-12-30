import java.io.FileInputStream
import java.util.Properties
import org.gradle.api.GradleException

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
val hasKeystoreProperties = keystorePropertiesFile.exists()
if (hasKeystoreProperties) {
    FileInputStream(keystorePropertiesFile).use { keystoreProperties.load(it) }
}
val isSplitPerAbi =
    project.findProperty("split-per-abi")?.toString()?.toBoolean() == true

android {
    namespace = "id.web.marcelio.kawi"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "id.web.marcelio.kawi"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // Kawi targets arm64-v8a exclusively on Android (MuPDF, Piper, and Kokoro
        // only ship arm64-v8a native libraries). Override Flutter Gradle Plugin's
        // default PLATFORM_ABI_LIST so third-party AAR/plugin binaries for
        // armeabi-v7a and x86_64 (e.g., onnxruntime-android, jni) are not leaked
        // into the APK. Guarded against --split-per-abi to avoid AGP conflicts.
        if (!isSplitPerAbi) {
            ndk {
                abiFilters.clear()
                abiFilters.add("arm64-v8a")
            }
        }
    }

    signingConfigs {
        if (hasKeystoreProperties) {
            create("release") {
                val storeFilePath = keystoreProperties.getProperty("storeFile")?.trim().orEmpty()
                val storePwd = keystoreProperties.getProperty("storePassword").orEmpty()
                val alias = keystoreProperties.getProperty("keyAlias")?.trim().orEmpty()
                val keyPwd = keystoreProperties.getProperty("keyPassword").orEmpty()
                if (storeFilePath.isEmpty() || storePwd.isEmpty() || alias.isEmpty() || keyPwd.isEmpty()) {
                    throw GradleException(
                        "android/key.properties is incomplete; storeFile, storePassword, keyAlias, and keyPassword are required.",
                    )
                }
                storeFile = file(storeFilePath)
                storePassword = storePwd
                keyAlias = alias
                keyPassword = keyPwd
            }
        }
    }

    buildTypes {
        release {
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
            if (hasKeystoreProperties) {
                signingConfig = signingConfigs.getByName("release")
            } else if (System.getenv("CI") == "true") {
                throw GradleException(
                    "Release signing is required in CI: android/key.properties not found.",
                )
            } else {
                signingConfig = signingConfigs.getByName("debug")
            }
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
