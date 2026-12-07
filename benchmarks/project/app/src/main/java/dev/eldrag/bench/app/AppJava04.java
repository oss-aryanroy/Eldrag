package dev.eldrag.bench.app;

import dev.eldrag.bench.service.Service10;

public final class AppJava04 {
    private AppJava04() {}

    public static String describe(String input) {
        return new Service10().jsonSnapshot(input);
    }
}
