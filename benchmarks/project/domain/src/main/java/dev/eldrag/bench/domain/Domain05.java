package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common05;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain05 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common05.compute(5L);
    }

    public static long score(String input) {
        long base = Common05.compute(input.length() + 5L) + Domain04.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common05.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
