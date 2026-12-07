package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common15;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain15 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common15.compute(15L);
    }

    public static long score(String input) {
        long base = Common15.compute(input.length() + 15L) + Domain14.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common15.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
