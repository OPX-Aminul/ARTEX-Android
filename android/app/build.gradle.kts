import java.io.File

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.opx.artex"
    compileSdk = 34

    defaultConfig {
        applicationId = "com.opx.artex"
        minSdk = 26
        targetSdk = 34
        versionCode = (System.getenv("ARTEX_VERSION_CODE") ?: "1").toInt()
        versionName = System.getenv("ARTEX_VERSION_NAME") ?: "1.0.0"
    }

    signingConfigs {
        create("release") {
            val ks = System.getenv("ARTEX_KEYSTORE_PATH")
            if (!ks.isNullOrBlank() && File(ks).exists()) {
                storeFile = File(ks)
                storePassword = System.getenv("ARTEX_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("ARTEX_KEY_ALIAS") ?: "artex"
                keyPassword = System.getenv("ARTEX_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            isShrinkResources = false
            val ks = System.getenv("ARTEX_KEYSTORE_PATH")
            if (!ks.isNullOrBlank() && File(ks).exists()) {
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
        }
    }
}

dependencies {
}
