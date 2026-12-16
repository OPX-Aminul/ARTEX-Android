import java.io.File

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.opx.damm"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.opx.damm"
        minSdk = 26
        targetSdk = 34
        versionCode = (System.getenv("OPX_VERSION_CODE") ?: "1").toInt()
        versionName = System.getenv("OPX_VERSION_NAME") ?: "1.0.0"
    }

    // A fixed release key is committed at android/opx-release.p12 so every build
    // has the same signature and new APKs install over the old app.
    val defaultKs = rootProject.file("opx-release.p12")
    val ksPath = System.getenv("OPX_KEYSTORE_PATH")?.takeIf { it.isNotBlank() } ?: defaultKs.absolutePath
    val ksFile = File(ksPath)
    val ksPass = System.getenv("OPX_KEYSTORE_PASSWORD") ?: "opx-damm-release-2026"

    signingConfigs {
        create("release") {
            if (ksFile.exists()) {
                storeFile = ksFile
                storePassword = ksPass
                keyAlias = System.getenv("OPX_KEY_ALIAS") ?: "opx"
                keyPassword = System.getenv("OPX_KEY_PASSWORD") ?: ksPass
                storeType = "PKCS12"
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            isShrinkResources = false
            if (ksFile.exists()) {
                signingConfig = signingConfigs.getByName("release")
            }
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions {
        jvmTarget = "17"
    }
    packaging {
        jniLibs {
            useLegacyPackaging = true
            // Bundled tools are prebuilt Go/musl binaries; never strip them.
            keepDebugSymbols += "**/*.so"
        }
    }
}

dependencies {
}
