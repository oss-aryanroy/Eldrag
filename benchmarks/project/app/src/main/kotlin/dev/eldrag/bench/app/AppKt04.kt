package dev.eldrag.bench.app

import dev.eldrag.bench.service.Service04

object AppKt04 {
    fun runPart(input: String): String {
        val svc = Service04()
        return svc.summarize(input)
    }
}
