package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common12;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain12 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common12.compute(12L);
    }

    public static long score(String input) {
        long base = Common12.compute(input.length() + 12L) + Domain11.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common12.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
