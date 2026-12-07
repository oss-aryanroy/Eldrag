package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common03 {
    private static final Logger LOG = LoggerFactory.getLogger(Common03.class);

    private Common03() {}

    public static long compute(long seed) {
        long v = (Common02.compute(seed + 1)) ^ (3L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common03 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common03:" + input;
    }
}
