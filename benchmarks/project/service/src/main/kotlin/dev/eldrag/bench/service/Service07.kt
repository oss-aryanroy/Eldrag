package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain07
import org.apache.commons.lang3.StringUtils

class Service07 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service06().summarize(name)
        val score = Domain07.score(norm)
        return if (prev.isEmpty()) "Service07($norm=$score)" else "$prev|Service07($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain07.toJson(name)
}
