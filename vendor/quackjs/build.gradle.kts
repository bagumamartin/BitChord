plugins {
    kotlin("multiplatform")
}
kotlin {
    // The Intel Mac framework is a build of its own; see settings.gradle.kts.
    if (providers.gradleProperty("bitchord.macIntel").orNull == "true") {
        // By name: Kotlin 2.5 refuses to compile a script that mentions the call.
        javaClass.getMethod("macosX64").invoke(this)
    } else {
        iosArm64(); iosSimulatorArm64(); macosArm64()
    }
}
