plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
}

android {
    namespace = "com.podvoice.podcam"
    compileSdk = 35

    defaultConfig {
        applicationId = "com.podvoice.podcam"
        minSdk = 26
        targetSdk = 35
        // CI pasa -PversionCode/-PversionName con el numero de build (Play exige que suba en cada subida).
        versionCode = (project.findProperty("versionCode") as String?)?.toInt() ?: 1
        versionName = (project.findProperty("versionName") as String?) ?: "0.1.0"
    }

    // Firma para Google Play: CI la toma de los secretos del repo (ver podcam/PUBLICAR.md).
    val keystore = System.getenv("PODCAM_KEYSTORE")
    signingConfigs {
        if (keystore != null) {
            create("upload") {
                storeFile = file(keystore)
                storePassword = System.getenv("PODCAM_KEYSTORE_PASSWORD")
                keyAlias = System.getenv("PODCAM_KEY_ALIAS")
                keyPassword = System.getenv("PODCAM_KEY_PASSWORD")
            }
        }
    }

    buildTypes {
        release {
            isMinifyEnabled = false
            if (keystore != null) signingConfig = signingConfigs.getByName("upload")
        }
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    testOptions { unitTests.all { it.systemProperties(System.getProperties().filterKeys { k -> k.toString().startsWith("podcam.") }.mapKeys { it.key.toString() }) } }
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}
