package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common04 {
    private static final Logger LOG = LoggerFactory.getLogger(Common04.class);

    private Common04() {}

    public static long compute(long seed) {
        long v = (Common03.compute(seed + 1)) ^ (4L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common04 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common04:" + input;
    }
}
