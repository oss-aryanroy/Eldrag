package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common13 {
    private static final Logger LOG = LoggerFactory.getLogger(Common13.class);

    private Common13() {}

    public static long compute(long seed) {
        long v = (Common12.compute(seed + 1)) ^ (13L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common13 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common13:" + input;
    }
}
