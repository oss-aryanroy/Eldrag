package dev.eldrag.core;

import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

public class Formatter {
    private static final Logger LOG = LoggerFactory.getLogger(Formatter.class);

    public static String tag(String module, String message) {
        LOG.debug("Formatting message for {}", module);
        return "[" + module + "] " + message;
    }
}
