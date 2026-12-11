pluginManagement {
    repositories {
        google {
            content {
                includeGroupByRegex("com\\.android.*")
                includeGroupByRegex("com\\.google.*")
                includeGroupByRegex("androidx.*")
            }
        }
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        // Ahead of Maven Central, for Robolectric only; see robolectricRepository in gradle.properties.
        maven {
            name = "robolectricMirror"
            url = uri(providers.gradleProperty("robolectricRepository").get())
            content { includeGroup("org.robolectric") }
        }
        mavenCentral()
    }
}

rootProject.name = "spotflow-android-gateway"

include(":spotflow-ble-gateway")
include(":app")
