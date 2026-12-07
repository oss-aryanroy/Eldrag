package dev.eldrag.bench.app

import dev.eldrag.bench.service.Service02

object AppKt02 {
    fun runPart(input: String): String {
        val svc = Service02()
        return svc.summarize(input)
    }
}
