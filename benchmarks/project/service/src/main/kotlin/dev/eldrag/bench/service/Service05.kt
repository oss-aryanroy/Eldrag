package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain05
import org.apache.commons.lang3.StringUtils

class Service05 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service04().summarize(name)
        val score = Domain05.score(norm)
        return if (prev.isEmpty()) "Service05($norm=$score)" else "$prev|Service05($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain05.toJson(name)
}
