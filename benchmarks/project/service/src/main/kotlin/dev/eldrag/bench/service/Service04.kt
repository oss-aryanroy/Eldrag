package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain04
import org.apache.commons.lang3.StringUtils

class Service04 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service03().summarize(name)
        val score = Domain04.score(norm)
        return if (prev.isEmpty()) "Service04($norm=$score)" else "$prev|Service04($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain04.toJson(name)
}
