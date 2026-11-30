plugins {
    alias(libs.plugins.android.library) apply false
    alias(libs.plugins.android.application) apply false
    alias(libs.plugins.kotlin.android) apply false
    alias(libs.plugins.binary.compatibility.validator) apply false
}

// Robolectric downloads the Android runtimes itself while tests run, not through Gradle; point it at the
// same mirror (see robolectricRepository in gradle.properties).
val robolectricRepository: String = providers.gradleProperty("robolectricRepository").get()
subprojects {
    tasks.withType<Test>().configureEach {
        systemProperty("robolectric.dependency.repo.url", robolectricRepository.removeSuffix("/"))
        systemProperty("robolectric.dependency.repo.id", "robolectricMirror")
    }
}
