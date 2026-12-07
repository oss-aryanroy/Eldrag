package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common09;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain09 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common09.compute(9L);
    }

    public static long score(String input) {
        long base = Common09.compute(input.length() + 9L) + Domain08.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common09.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
