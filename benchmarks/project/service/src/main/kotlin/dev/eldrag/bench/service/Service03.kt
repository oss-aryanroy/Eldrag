package dev.eldrag.bench.service

import dev.eldrag.bench.domain.Domain03
import org.apache.commons.lang3.StringUtils

class Service03 {
    fun summarize(name: String): String {
        val norm = StringUtils.capitalize(StringUtils.trimToEmpty(name))
        val prev = Service02().summarize(name)
        val score = Domain03.score(norm)
        return if (prev.isEmpty()) "Service03($norm=$score)" else "$prev|Service03($norm=$score)"
    }

    fun jsonSnapshot(name: String): String = Domain03.toJson(name)
}
