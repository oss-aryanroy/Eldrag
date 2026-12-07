package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain02
import org.apache.commons.lang3.StringUtils

class Service02 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service01().summarize(name)
        val score = Domain02.score(norm)
        return if (prev.isEmpty()) "Service02($norm=$score)" else "$prev|Service02($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain02.toJson(name)
}
