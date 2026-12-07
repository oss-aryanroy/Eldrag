package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common11 {
    private static final Logger LOG = LoggerFactory.getLogger(Common11.class);

    private Common11() {}

    public static long compute(long seed) {
        long v = (Common10.compute(seed + 1)) ^ (11L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common11 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common11:" + input;
    }
}
