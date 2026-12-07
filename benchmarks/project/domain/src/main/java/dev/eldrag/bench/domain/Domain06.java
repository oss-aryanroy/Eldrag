package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common06;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain06 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common06.compute(6L);
    }

    public static long score(String input) {
        long base = Common06.compute(input.length() + 6L) + Domain05.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common06.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
