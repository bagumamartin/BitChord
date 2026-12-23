pluginManagement {
    repositories {
        gradlePluginPortal()
        mavenCentral()
        google()
    }
    // Kotlin 2.5 refuses the macosX64 target, so the Intel Mac framework, and only
    // that (-Pbitchord.macIntel=true, set by scripts/build-shared-framework.sh), is
    // built with 2.4. The nativecoroutines plugin brings its own Kotlin Gradle
    // plugin onto the classpath: 1.0.7 is the one for 2.4.21, and a newer one
    // would silently raise the build back to 2.5.
    val macIntel = providers.gradleProperty("bitchord.macIntel").orNull == "true"
    val kotlinVersion = if (macIntel) "2.4.21" else "2.5.0"
    plugins {
        kotlin("multiplatform") version kotlinVersion
        kotlin("plugin.serialization") version kotlinVersion
        id("com.rickclephas.kmp.nativecoroutines") version if (macIntel) "1.0.7" else "1.0.8"
    }
}

dependencyResolutionManagement {
    repositories {
        mavenCentral()
        google()
    }
}

rootProject.name = "bitchord-apple"

include(":shared")

include(":innertubex")
project(":innertubex").projectDir = file("vendor/innertubex")

include(":quackjs")
project(":quackjs").projectDir = file("vendor/quackjs")
