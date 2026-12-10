package com.flashcom.flashcom

import android.content.Context
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraManager
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import java.util.concurrent.locks.LockSupport
import kotlin.math.abs

/** Something that can be switched on and off: the torch, or the torch via an open camera session. */
fun interface Light {
    fun set(on: Boolean)
}

/**
 * Plays a light schedule (signed microsecond runs, + = on, - = off) with absolute
 * deadlines on a high priority thread, so call latency never accumulates.
 */
class LightPlayer(private val onEvent: (Map<String, Any?>) -> Unit) {
    @Volatile private var running = false
    private var thread: Thread? = null

    val isPlaying get() = running

    /**
     * @param onLeadUs switch ON this much earlier than scheduled, to cancel the torch's
     *   slower turn-on (measured by the timing test). Clamped to 40% of the shortest run.
     */
    fun play(light: Light, runs: IntArray, loop: Boolean, loopGapMs: Int, onLeadUs: Int = 0) {
        stop()
        running = true
        val totalUs = runs.sumOf { abs(it).toLong() }
        val minRun = runs.minOfOrNull { abs(it) } ?: 0
        val lead = (onLeadUs.coerceAtLeast(0).coerceAtMost((minRun * 0.4).toInt())).toLong() * 1000L
        thread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            var cur = false
            var rounds = 0
            try {
                light.set(false)
                var deadline = System.nanoTime() + 50_000_000L
                waitUntil(deadline)
                do {
                    val start = deadline
                    onEvent(mapOf("type" to "tx", "state" to "round", "round" to rounds, "totalMs" to totalUs / 1000))
                    for (r in runs) {
                        if (!running) break
                        val on = r > 0
                        if (on != cur) {
                            waitUntil(if (on) deadline - lead else deadline)
                            light.set(on)
                            cur = on
                        }
                        deadline += abs(r).toLong() * 1000L
                    }
                    waitUntil(deadline)
                    rounds++
                    if (loop && running && loopGapMs > 0) {
                        if (cur) { light.set(false); cur = false }
                        deadline += loopGapMs * 1_000_000L
                        waitUntil(deadline)
                    }
                    val lateMs = (System.nanoTime() - deadline) / 1e6
                    if (lateMs > 50) deadline = System.nanoTime() // fell behind (e.g. app paused): resync
                    if (start == deadline) break
                } while (loop && running)
            } catch (e: Exception) {
                onEvent(mapOf("type" to "tx", "state" to "error", "message" to (e.message ?: e.toString())))
            } finally {
                try { light.set(false) } catch (_: Exception) {}
                running = false
                onEvent(mapOf("type" to "tx", "state" to "done", "rounds" to rounds))
            }
        }, "flashcom-tx")
        thread!!.start()
    }

    fun stop() {
        running = false
        thread?.join(500)
        thread = null
    }

    private fun waitUntil(deadline: Long) {
        while (running) {
            val rem = deadline - System.nanoTime()
            if (rem <= 0) return
            if (rem > 2_000_000L) LockSupport.parkNanos(rem - 1_500_000L) else Thread.yield()
        }
    }
}

/** Torch through CameraManager.setTorchMode (camera must be closed). */
class TorchLight(context: Context, private val strength: Int) : Light {
    private val cm = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    val cameraId: String = findTorchCamera(cm) ?: throw IllegalStateException("No flashlight on this device")

    override fun set(on: Boolean) {
        if (on && strength > 1 && Build.VERSION.SDK_INT >= 33) {
            cm.turnOnTorchWithStrengthLevel(cameraId, strength)
        } else {
            cm.setTorchMode(cameraId, on)
        }
    }

    companion object {
        fun findTorchCamera(cm: CameraManager): String? {
            var fallback: String? = null
            for (id in cm.cameraIdList) {
                val c = cm.getCameraCharacteristics(id)
                if (c.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) != true) continue
                if (c.get(CameraCharacteristics.LENS_FACING) == CameraCharacteristics.LENS_FACING_BACK) return id
                if (fallback == null) fallback = id
            }
            return fallback
        }

        fun maxStrength(context: Context): Int {
            if (Build.VERSION.SDK_INT < 33) return 1
            val cm = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val id = findTorchCamera(cm) ?: return 0
            return cm.getCameraCharacteristics(id).get(CameraCharacteristics.FLASH_INFO_STRENGTH_MAXIMUM_LEVEL) ?: 1
        }

        /**
         * Software latency test: time from setTorchMode() to the TorchCallback.
         * Gives an upper bound for the switching rate; the optical test is authoritative.
         */
        fun latencyTest(context: Context, cycles: Int): Map<String, Any?> {
            val cm = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
            val id = findTorchCamera(cm) ?: return mapOf("error" to "No flashlight")
            val ht = HandlerThread("torch-cb").apply { start() }
            val handler = Handler(ht.looper)
            val latch = AtomicReference(CountDownLatch(1))
            val want = AtomicBoolean(false)
            val stamp = AtomicLong(0L)
            val cb = object : CameraManager.TorchCallback() {
                override fun onTorchModeChanged(cameraId: String, enabled: Boolean) {
                    if (cameraId == id && enabled == want.get()) {
                        stamp.set(System.nanoTime())
                        latch.get().countDown()
                    }
                }
            }
            cm.registerTorchCallback(cb, handler)
            val on = ArrayList<Double>()
            val off = ArrayList<Double>()
            var failures = 0
            try {
                cm.setTorchMode(id, false)
                Thread.sleep(150)
                for (i in 0 until cycles) {
                    for (state in listOf(true, false)) {
                        want.set(state)
                        val l = CountDownLatch(1)
                        latch.set(l)
                        val t0 = System.nanoTime()
                        cm.setTorchMode(id, state)
                        if (l.await(1, TimeUnit.SECONDS)) {
                            val ms = (stamp.get() - t0) / 1e6
                            if (state) on.add(ms) else off.add(ms)
                        } else failures++
                    }
                    Thread.sleep(30)
                }
            } finally {
                try { cm.setTorchMode(id, false) } catch (_: Exception) {}
                cm.unregisterTorchCallback(cb)
                ht.quitSafely()
            }
            val onMs = on.sortedOrNull()
            val offMs = off.sortedOrNull()
            val cycleMs = (onMs ?: 0.0) + (offMs ?: 0.0)
            return mapOf(
                "onMs" to onMs, "offMs" to offMs, "failures" to failures,
                "maxHz" to if (cycleMs > 0) 1000.0 / cycleMs else null,
            )
        }

        private fun List<Double>.sortedOrNull(): Double? =
            if (isEmpty()) null else sorted()[size / 2] // median
    }
}
