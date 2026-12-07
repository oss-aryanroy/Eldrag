package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common07;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain07 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common07.compute(7L);
    }

    public static long score(String input) {
        long base = Common07.compute(input.length() + 7L) + Domain06.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common07.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
