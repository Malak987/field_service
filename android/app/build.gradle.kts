import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing is read from a LOCAL, untracked file: android/key.properties
// (ignored by git). Expected keys: storeFile, storePassword, keyAlias,
// keyPassword. `storeFile` may be absolute or relative to android/app.
//
// Release builds are NEVER signed with the debug key and NEVER produced
// unsigned: any task that builds the `release` variant (assembleRelease,
// bundleRelease, `flutter build appbundle`, `flutter build apk --release`,
// `flutter run --release`) fails fast with a clear message when the upload
// key configuration is missing or incomplete. Debug/profile builds are not
// affected. Secret values are never printed.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    keystorePropertiesFile.inputStream().use { keystoreProperties.load(it) }
    val missing = listOf("storeFile", "storePassword", "keyAlias", "keyPassword")
        .filter { keystoreProperties.getProperty(it).isNullOrBlank() }
    if (missing.isNotEmpty()) {
        throw GradleException(
            "android/key.properties is missing required properties: $missing " +
                "(values are never printed). See STORE_SETUP.md, section 3."
        )
    }
}

android {
    // Play package name. Must match the Google Play Console listing exactly;
    // never change it after the first upload.
    namespace = "com.heimwerk.api"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // Google Play application ID (package name) — see `namespace` above.
        applicationId = "api.Heimwerk.com"
        // SDK levels come from the Flutter Gradle plugin (Flutter 3.47.x:
        // minSdk 24, compileSdk 36, targetSdk 36). targetSdk 36 satisfies the
        // Google Play requirement for new apps/updates since 2026-08-31.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                storeFile = file(keystoreProperties.getProperty("storeFile"))
                storePassword = keystoreProperties.getProperty("storePassword")
                keyAlias = keystoreProperties.getProperty("keyAlias")
                keyPassword = keystoreProperties.getProperty("keyPassword")
            }
        }
    }

    buildTypes {
        release {
            // R8 code shrinking/obfuscation and resource shrinking are enabled
            // for release by the Flutter Gradle plugin (with Flutter's ProGuard
            // rules plus android/app/proguard-rules.pro when present).
            if (hasReleaseKeystore) {
                signingConfig = signingConfigs.getByName("release")
            }
            // No else branch on purpose: without key.properties the
            // verifyReleaseSigning task below stops the build.
        }
    }
}

// Fail-fast guard for every task graph that builds the release variant.
// Captures only plain values (configuration-cache friendly) and never prints
// secret values — only property names and whether the keystore file exists.
val releaseKeystorePath: String? =
    if (hasReleaseKeystore) file(keystoreProperties.getProperty("storeFile")).absolutePath else null
val verifyReleaseSigning = tasks.register("verifyReleaseSigning") {
    group = "verification"
    description = "Fails the release build when the upload key configuration is missing."
    doLast {
        if (releaseKeystorePath == null) {
            throw GradleException(
                "Release signing is not configured: android/key.properties was not found. " +
                    "Refusing to build an unsigned or debug-signed release. " +
                    "Create android/key.properties locally (storeFile, storePassword, " +
                    "keyAlias, keyPassword) pointing at the existing upload keystore. " +
                    "See STORE_SETUP.md, section 3."
            )
        }
        if (!File(releaseKeystorePath).isFile) {
            throw GradleException(
                "Release signing is misconfigured: the keystore referenced by " +
                    "android/key.properties (storeFile) does not exist on this machine. " +
                    "Do NOT generate a new key — restore the existing upload keystore."
            )
        }
    }
}
tasks.matching { it.name == "preReleaseBuild" }.configureEach {
    dependsOn(verifyReleaseSigning)
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
