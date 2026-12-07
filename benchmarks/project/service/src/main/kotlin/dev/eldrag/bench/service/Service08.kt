package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain08
import org.apache.commons.lang3.StringUtils

class Service08 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service07().summarize(name)
        val score = Domain08.score(norm)
        return if (prev.isEmpty()) "Service08($norm=$score)" else "$prev|Service08($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain08.toJson(name)
}
