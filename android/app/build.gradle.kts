plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Releases use the same explicitly supplied key on every machine. Development
// CI may opt into debug signing, but a normal release must never fall back to it.
val releaseKeyPath = System.getenv("ANDROID_KEYSTORE_PATH")
val allowDebugSigning = System.getenv("FIVE_MORE_ALLOW_DEBUG_SIGNING") == "true"
val isDevelopmentBuild = allowDebugSigning && releaseKeyPath == null
// A one-off phone check cannot update an older dev install signed by
// another key. Give it its own slot without changing the normal variants.
val isolatedCandidate = System.getenv("FIVE_MORE_ISOLATED_CANDIDATE") == "true"
if (isolatedCandidate) {
    require(isDevelopmentBuild && !System.getenv("FIVE_MORE_DEVELOPMENT_KEYSTORE").isNullOrBlank()) {
        "An isolated candidate requires development signing with a dedicated keystore"
    }
}

android {
    namespace = "dev.ilyamedve.fivemore"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "dev.ilyamedve.fivemore"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        create("release") {
            // A missing key fails validateSigningRelease; debug builds still work.
            storeFile = file(releaseKeyPath ?: "missing-release-key.jks")
            storePassword = System.getenv("ANDROID_KEYSTORE_PASSWORD") ?: ""
            keyAlias = System.getenv("ANDROID_KEY_ALIAS") ?: ""
            keyPassword = System.getenv("ANDROID_KEY_PASSWORD") ?: ""
        }
    }

    // Even a machine whose default debug certificate matches the early pilot
    // must not produce an in-place update with development signing.
    if (isDevelopmentBuild) {
        val resources = if (isolatedCandidate) "src/candidate/res" else "src/development/res"
        sourceSets.getByName("release").res.srcDir(resources)
        System.getenv("FIVE_MORE_DEVELOPMENT_KEYSTORE")?.let { developmentStore ->
            signingConfigs.getByName("debug").storeFile = file(developmentStore)
        }
    }

    buildTypes {
        release {
            if (isDevelopmentBuild) {
                applicationIdSuffix = if (isolatedCandidate) ".development.qa" else ".development"
                versionNameSuffix = "-dev"
            }
            signingConfig = signingConfigs.getByName(
                if (isDevelopmentBuild) "debug" else "release"
            )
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

dependencies {
    testImplementation("junit:junit:4.13.2")
}
