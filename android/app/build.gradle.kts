//build.gradle.kts
import java.util.Properties
import java.io.FileInputStream

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
    id("com.google.gms.google-services")
}

// FIXED (D45): release builds were signed with the debug key, which cannot
// be distributed. Signing credentials are read from android/key.properties,
// which MUST be listed in .gitignore and never committed.
//
// If key.properties is absent (a fresh clone, or a machine that only ever
// does debug builds) the release config falls back to the debug key exactly
// as before, so `flutter run --release` keeps working locally. The build
// prints a loud warning in that case so a debug-signed artifact can never
// be shipped by accident.
val keystorePropertiesFile = rootProject.file("key.properties")
val keystoreProperties = Properties()
val hasReleaseKeystore = keystorePropertiesFile.exists()
if (hasReleaseKeystore) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
} else {
    logger.warn(
        "WARNING: android/key.properties not found. Release builds will be " +
        "signed with the DEBUG key and cannot be published to Google Play."
    )
}

android {
    namespace = "com.example.my_cloud_app"
    compileSdk = 37
    ndkVersion = flutter.ndkVersion

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // FIXED (D44): was "com.example.my_cloud_app". Google Play rejects
        // every com.example.* package. This value is PERMANENT after the
        // first upload and can never be changed, so confirm it before you
        // publish.
        //
        // `namespace` above is deliberately left alone: it only names the
        // generated R class and changing it would force MainActivity.kt to
        // move to a new package directory. applicationId is what Play keys
        // on, and the two do not have to match.
        applicationId = "com.jcloud.mycloud"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Phase 1 update system: both channels keep the same applicationId
    // (com.jcloud.mycloud). The sideload flavor carries the update
    // downloader/installer and its REQUEST_INSTALL_PACKAGES permission;
    // the play flavor has neither and will use Play In-App Updates in a
    // later phase. Release builds use --flavor sideload.
    flavorDimensions += "channel"
    productFlavors {
        create("sideload") {
            dimension = "channel"
        }
        create("play") {
            dimension = "channel"
        }
    }

    signingConfigs {
        if (hasReleaseKeystore) {
            create("release") {
                keyAlias = keystoreProperties["keyAlias"] as String
                keyPassword = keystoreProperties["keyPassword"] as String
                storeFile = keystoreProperties["storeFile"]?.let { file(it) }
                storePassword = keystoreProperties["storePassword"] as String
            }
        }
    }

    buildTypes {
        release {
            signingConfig = if (hasReleaseKeystore) {
                signingConfigs.getByName("release")
            } else {
                signingConfigs.getByName("debug")
            }
            // Left off deliberately. Enabling shrinking is a separate,
            // testable change - turning it on in the same commit as the
            // signing fix would make a crash impossible to attribute.
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

dependencies {
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}

flutter {
    source = "../.."
}
