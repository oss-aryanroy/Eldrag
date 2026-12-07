package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common05 {
    private static final Logger LOG = LoggerFactory.getLogger(Common05.class);

    private Common05() {}

    public static long compute(long seed) {
        long v = (Common04.compute(seed + 1)) ^ (5L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common05 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common05:" + input;
    }
}
