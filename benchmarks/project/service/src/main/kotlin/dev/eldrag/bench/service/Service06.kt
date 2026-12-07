package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain06
import org.apache.commons.lang3.StringUtils

class Service06 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service05().summarize(name)
        val score = Domain06.score(norm)
        return if (prev.isEmpty()) "Service06($norm=$score)" else "$prev|Service06($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain06.toJson(name)
}
