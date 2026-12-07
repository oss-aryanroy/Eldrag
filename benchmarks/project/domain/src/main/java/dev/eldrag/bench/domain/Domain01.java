package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common01;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain01 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common01.compute(1L);
    }

    public static long score(String input) {
        long base = Common01.compute(input.length() + 1L);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common01.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
