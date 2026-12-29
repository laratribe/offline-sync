// Compiles resources/android/src against stubs of the NativePHP classes it uses
// and tests it on Robolectric (testDebugUnitTest) and on a device or emulator
// (connectedDebugAndroidTest). Versions match NativePHP Mobile's own template.
plugins {
    id("com.android.library") version "8.13.2"
    id("org.jetbrains.kotlin.android") version "2.0.0"
}

android {
    namespace = "com.laratribe.offlinesync.tests"
    compileSdk = 36
    defaultConfig {
        minSdk = 26
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    sourceSets {
        getByName("main").java.srcDirs("../../resources/android/src", "src/stubs/kotlin")
        getByName("test").java.srcDir("src/sharedTest/kotlin")
        getByName("test").resources.srcDirs("../Fixtures", "src/test/resources")
        getByName("androidTest").java.srcDirs("src/sharedTest/kotlin", "src/androidTest/kotlin")
        getByName("androidTest").resources.srcDir("../Fixtures")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    kotlinOptions { jvmTarget = "17" }
    testOptions.unitTests.isIncludeAndroidResources = true
    packaging.resources.excludes += "META-INF/*"
}

dependencies {
    // The same coordinates as nativephp.json.
    implementation("androidx.work:work-runtime:2.10.5")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("androidx.core:core-ktx:1.13.1")

    for (configuration in listOf("testImplementation", "androidTestImplementation")) {
        configuration("junit:junit:4.13.2")
        configuration("androidx.test:core:1.6.1")
        configuration("androidx.test.ext:junit:1.2.1")
        configuration("com.squareup.okhttp3:mockwebserver:4.12.0")
    }
    testImplementation("org.robolectric:robolectric:4.14.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.work:work-testing:2.10.5")
}
