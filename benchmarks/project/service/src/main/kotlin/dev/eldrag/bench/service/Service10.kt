package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain10
import org.apache.commons.lang3.StringUtils

class Service10 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service09().summarize(name)
        val score = Domain10.score(norm)
        return if (prev.isEmpty()) "Service10($norm=$score)" else "$prev|Service10($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain10.toJson(name)
}
