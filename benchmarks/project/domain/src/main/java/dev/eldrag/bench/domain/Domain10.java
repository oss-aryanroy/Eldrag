package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common10;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain10 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common10.compute(10L);
    }

    public static long score(String input) {
        long base = Common10.compute(input.length() + 10L) + Domain09.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common10.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
