package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common02;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain02 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common02.compute(2L);
    }

    public static long score(String input) {
        long base = Common02.compute(input.length() + 2L) + Domain01.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common02.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
