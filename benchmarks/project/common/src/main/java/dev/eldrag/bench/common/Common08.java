package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common08 {
    private static final Logger LOG = LoggerFactory.getLogger(Common08.class);

    private Common08() {}

    public static long compute(long seed) {
        long v = (Common07.compute(seed + 1)) ^ (8L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common08 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common08:" + input;
    }
}
