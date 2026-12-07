plugins {
    application
    kotlin("jvm") version "2.1.20"
}

dependencies {
    implementation(project(":service"))
    testImplementation("junit:junit:4.13.2")
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}

kotlin {
    jvmToolchain(21)
}

application {
    mainClass.set("dev.eldrag.bench.app.BenchMain")
}
