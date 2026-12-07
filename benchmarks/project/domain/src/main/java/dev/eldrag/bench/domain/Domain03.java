package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common03;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain03 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common03.compute(3L);
    }

    public static long score(String input) {
        long base = Common03.compute(input.length() + 3L) + Domain02.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common03.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
