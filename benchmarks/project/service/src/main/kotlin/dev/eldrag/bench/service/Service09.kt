package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain09
import org.apache.commons.lang3.StringUtils

class Service09 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service08().summarize(name)
        val score = Domain09.score(norm)
        return if (prev.isEmpty()) "Service09($norm=$score)" else "$prev|Service09($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain09.toJson(name)
}
