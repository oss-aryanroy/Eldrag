package dev.eldrag.bench.app;

import dev.eldrag.bench.service.Service11;

public final class AppJava05 {
    private AppJava05() {}

    public static String describe(String input) {
        return new Service11().jsonSnapshot(input);
    }
}
