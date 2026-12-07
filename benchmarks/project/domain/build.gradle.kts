plugins {
    `java-library`
}

dependencies {
    api(project(":common"))
    api("com.google.code.gson:gson:2.11.0")
}

java {
    toolchain {
        languageVersion.set(JavaLanguageVersion.of(21))
    }
}
