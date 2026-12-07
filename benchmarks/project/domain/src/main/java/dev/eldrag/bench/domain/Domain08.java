package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common08;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain08 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common08.compute(8L);
    }

    public static long score(String input) {
        long base = Common08.compute(input.length() + 8L) + Domain07.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common08.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
