package com.opx.damm

/**
 * Shared state between BackendService and MainActivity (same process).
 * MainActivity polls it to show live startup progress and the engine log.
 */
object EngineState {
    @Volatile var stage: String = "Starting engine"
    @Volatile var progress: Int = -1
    @Volatile var detail: String = ""
    @Volatile var running: Boolean = false
    @Volatile var failed: String = ""
    @Volatile var logPath: String = "Download/OPX Damm/artex.log"

    private val lines = ArrayDeque<String>()

    @Synchronized
    fun log(line: String) {
        lines.addLast(line)
        while (lines.size > 300) {
            lines.removeFirst()
        }
    }

    @Synchronized
    fun tail(): String = lines.joinToString("\n")

    @Synchronized
    fun clearLog() {
        lines.clear()
    }

    fun update(newStage: String, newProgress: Int = -1, newDetail: String = "") {
        stage = newStage
        progress = newProgress
        detail = newDetail
    }
}
