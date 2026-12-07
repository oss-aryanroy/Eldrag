package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain11
import org.apache.commons.lang3.StringUtils

class Service11 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service10().summarize(name)
        val score = Domain11.score(norm)
        return if (prev.isEmpty()) "Service11($norm=$score)" else "$prev|Service11($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain11.toJson(name)
}
