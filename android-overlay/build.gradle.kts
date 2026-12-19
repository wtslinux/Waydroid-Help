plugins {
    id("com.android.application") version "8.5.2" apply false
    id("org.jetbrains.kotlin.android") version "1.9.24" apply false
}

// Build output NEVER goes inside the working tree: no .apk can end up next to the sources.
allprojects {
    val out = System.getenv("KEYMAPPER_BUILD_DIR")
        ?: "${System.getProperty("java.io.tmpdir")}/waydroid-keymapper-android-build"
    layout.buildDirectory.set(file("$out/${project.name}"))
}
