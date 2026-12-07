package dev.eldrag.bench.app;

import dev.eldrag.bench.service.Service09;

public final class AppJava03 {
    private AppJava03() {}

    public static String describe(String input) {
        return new Service09().jsonSnapshot(input);
    }
}
