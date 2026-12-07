plugins {
    application
    kotlin("jvm") version "2.1.20"
}

dependencies {
    implementation(project(":kit"))
    implementation("com.google.code.gson:gson:2.11.0")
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
    mainClass.set("dev.eldrag.app.AppLauncher")
}
