package dev.eldrag.bench.app

import dev.eldrag.bench.service.Service05

object AppKt05 {
    fun runPart(input: String): String {
        val svc = Service05()
        return svc.summarize(input)
    }
}
