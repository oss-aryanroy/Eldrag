package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common12 {
    private static final Logger LOG = LoggerFactory.getLogger(Common12.class);

    private Common12() {}

    public static long compute(long seed) {
        long v = (Common11.compute(seed + 1)) ^ (12L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common12 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common12:" + input;
    }
}
