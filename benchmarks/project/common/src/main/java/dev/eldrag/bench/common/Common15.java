package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common15 {
    private static final Logger LOG = LoggerFactory.getLogger(Common15.class);

    private Common15() {}

    public static long compute(long seed) {
        long v = (Common14.compute(seed + 1)) ^ (15L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common15 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common15:" + input;
    }
}
