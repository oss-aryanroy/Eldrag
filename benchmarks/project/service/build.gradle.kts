plugins {
    `java-library`
    kotlin("jvm") version "2.1.20"
}

dependencies {
    api(project(":domain"))
    implementation("org.apache.commons:commons-lang3:3.17.0")
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

kotlin {
    jvmToolchain(21)
}
