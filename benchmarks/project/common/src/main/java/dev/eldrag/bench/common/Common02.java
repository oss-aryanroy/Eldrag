package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common02 {
    private static final Logger LOG = LoggerFactory.getLogger(Common02.class);

    private Common02() {}

    public static long compute(long seed) {
        long v = (Common01.compute(seed + 1)) ^ (2L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common02 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common02:" + input;
    }
}
