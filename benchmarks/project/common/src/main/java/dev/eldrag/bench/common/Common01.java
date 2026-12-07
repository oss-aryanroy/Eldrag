package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common01 {
    private static final Logger LOG = LoggerFactory.getLogger(Common01.class);

    private Common01() {}

    public static long compute(long seed) {
        long v = (seed * 31 + 7) ^ (1L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common01 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common01:" + input;
    }
}
