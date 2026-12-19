plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "dev.waydroidtoolkit.keymapper"
    compileSdk = 34

    defaultConfig {
        applicationId = "dev.waydroidtoolkit.keymapper"
        minSdk = 26
        targetSdk = 33
        versionCode = (System.getenv("KEYMAPPER_VERSION_CODE") ?: "1").toInt()
        versionName = System.getenv("KEYMAPPER_VERSION_NAME") ?: "0.1.0"
    }

    // Signing material comes ONLY from the environment (CI secrets or ~/.local/state/... on your machine); nothing is committed.
    val ks = System.getenv("KEYMAPPER_KEYSTORE")
    if (ks != null) {
        signingConfigs.create("release") {
            storeFile = file(ks)
            storePassword = System.getenv("KEYMAPPER_KS_PASS")
            keyAlias = System.getenv("KEYMAPPER_KEY_ALIAS") ?: "keymapper"
            keyPassword = System.getenv("KEYMAPPER_KS_PASS")
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            if (ks != null) signingConfig = signingConfigs.getByName("release")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
}

// Framework-only app: no third-party dependencies to audit.
dependencies { }
