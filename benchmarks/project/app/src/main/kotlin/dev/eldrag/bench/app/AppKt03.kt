package dev.eldrag.bench.app

import dev.eldrag.bench.service.Service03

object AppKt03 {
    fun runPart(input: String): String {
        val svc = Service03()
        return svc.summarize(input)
    }
}
