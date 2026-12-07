package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common14;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain14 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common14.compute(14L);
    }

    public static long score(String input) {
        long base = Common14.compute(input.length() + 14L) + Domain13.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common14.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
