package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common14 {
    private static final Logger LOG = LoggerFactory.getLogger(Common14.class);

    private Common14() {}

    public static long compute(long seed) {
        long v = (Common13.compute(seed + 1)) ^ (14L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common14 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common14:" + input;
    }
}
