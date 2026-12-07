package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common13;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain13 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common13.compute(13L);
    }

    public static long score(String input) {
        long base = Common13.compute(input.length() + 13L) + Domain12.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common13.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
