package com.flashcom.flashcom

import java.nio.ByteBuffer

object NativeBridge {
    init {
        System.loadLibrary("flashcom")
    }

    @JvmStatic external fun processFrame(rx: Long, y: ByteBuffer, width: Int, height: Int, stride: Int, ts: Long): Int
    @JvmStatic external fun pushRuns(rx: Long, channel: Int, runs: IntArray, ts: Long): Int
    @JvmStatic external fun version(): Int
}
