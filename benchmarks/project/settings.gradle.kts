pluginManagement {
    repositories {
        gradlePluginPortal()
        mavenCentral()
    }
}

rootProject.name = "eldrag-bench"
include(":common", ":domain", ":service", ":app")
