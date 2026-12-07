package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain12
import org.apache.commons.lang3.StringUtils

class Service12 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service11().summarize(name)
        val score = Domain12.score(norm)
        return if (prev.isEmpty()) "Service12($norm=$score)" else "$prev|Service12($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain12.toJson(name)
}
