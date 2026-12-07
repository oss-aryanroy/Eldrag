package dev.eldrag.bench.app

import dev.eldrag.bench.service.Service01

object AppKt01 {
    fun runPart(input: String): String {
        val svc = Service01()
        return svc.summarize(input)
    }
}
