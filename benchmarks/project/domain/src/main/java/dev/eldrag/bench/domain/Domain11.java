package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common11;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain11 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common11.compute(11L);
    }

    public static long score(String input) {
        long base = Common11.compute(input.length() + 11L) + Domain10.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common11.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
