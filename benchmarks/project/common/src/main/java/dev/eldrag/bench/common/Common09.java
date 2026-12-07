package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common09 {
    private static final Logger LOG = LoggerFactory.getLogger(Common09.class);

    private Common09() {}

    public static long compute(long seed) {
        long v = (Common08.compute(seed + 1)) ^ (9L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common09 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common09:" + input;
    }
}
