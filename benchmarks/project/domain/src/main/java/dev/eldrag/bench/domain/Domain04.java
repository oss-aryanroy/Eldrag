package dev.eldrag.bench.domain;

import com.google.gson.Gson;
import dev.eldrag.bench.common.Common04;
import java.util.LinkedHashMap;
import java.util.Map;

public final class Domain04 {
    private static final Gson GSON = new Gson();

    public long value() {
        return Common04.compute(4L);
    }

    public static long score(String input) {
        long base = Common04.compute(input.length() + 4L) + Domain03.score(input);
        return base;
    }

    public static String toJson(String name) {
        Map<String, Object> m = new LinkedHashMap<>();
        m.put("node", Common04.label(name));
        m.put("score", score(name));
        return GSON.toJson(m);
    }
}
