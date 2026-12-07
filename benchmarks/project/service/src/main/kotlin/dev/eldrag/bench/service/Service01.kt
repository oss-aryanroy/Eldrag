package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain01
import org.apache.commons.lang3.StringUtils

class Service01 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = ""
        val score = Domain01.score(norm)
        return if (prev.isEmpty()) "Service01($norm=$score)" else "$prev|Service01($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain01.toJson(name)
}
