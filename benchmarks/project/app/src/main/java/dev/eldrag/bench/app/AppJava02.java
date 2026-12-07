package dev.eldrag.bench.app;

import dev.eldrag.bench.service.Service08;

public final class AppJava02 {
    private AppJava02() {}

    public static String describe(String input) {
        return new Service08().jsonSnapshot(input);
    }
}
