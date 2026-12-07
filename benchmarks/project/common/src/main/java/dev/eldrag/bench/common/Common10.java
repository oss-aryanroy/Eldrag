package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common10 {
    private static final Logger LOG = LoggerFactory.getLogger(Common10.class);

    private Common10() {}

    public static long compute(long seed) {
        long v = (Common09.compute(seed + 1)) ^ (10L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common10 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common10:" + input;
    }
}
