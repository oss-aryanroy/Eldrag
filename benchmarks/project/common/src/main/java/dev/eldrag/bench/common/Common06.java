package dev.eldrag.bench.common;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public final class Common06 {
    private static final Logger LOG = LoggerFactory.getLogger(Common06.class);

    private Common06() {}

    public static long compute(long seed) {
        long v = (Common05.compute(seed + 1)) ^ (6L * 2654435761L);
        if (LOG.isTraceEnabled()) {
            LOG.trace("Common06 value={}", v);
        }
        return v;
    }

    public static String label(String input) {
        return "Common06:" + input;
    }
}
