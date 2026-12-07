package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common07 {
    private static final Logger LOG = LoggerFactory.getLogger(Common07.class);

    private Common07() {}

    public static long compute(long seed) {
        long v = (Common06.compute(seed + 1)) ^ (7L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common07 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common07:" + input;
    }
}
