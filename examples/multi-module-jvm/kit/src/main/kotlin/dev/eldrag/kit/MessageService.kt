package dev.eldrag.kit

import dev.eldrag.core.Formatter
import org.apache.commons.lang3.StringUtils

class MessageService {
    fun compose(name: String): String {
        val clean = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        return Formatter.tag("kit", "Welcome, $clean")
    }
}
