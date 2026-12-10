package com.flashcom.flashcom

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbManager
import android.os.Build
import com.hoho.android.usbserial.driver.UsbSerialPort
import com.hoho.android.usbserial.driver.UsbSerialProber
import com.hoho.android.usbserial.util.SerialInputOutputManager

/**
 * USB OTG serial link to an ESP32 / Arduino running the FlashCom firmware.
 * Line based text protocol (see firmware/esp32/README.md). Received lines are
 * forwarded to Dart as events.
 */
class UsbSerialLink(private val context: Context, private val onEvent: (Map<String, Any?>) -> Unit) {
    private val usb = context.getSystemService(Context.USB_SERVICE) as UsbManager
    private var port: UsbSerialPort? = null
    private var io: SerialInputOutputManager? = null
    private val lineBuf = StringBuilder()

    companion object {
        const val ACTION_PERMISSION = "com.flashcom.flashcom.USB_PERMISSION"
    }

    private val permissionReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context, intent: Intent) {
            if (intent.action == ACTION_PERMISSION) {
                val granted = intent.getBooleanExtra(UsbManager.EXTRA_PERMISSION_GRANTED, false)
                onEvent(mapOf("type" to "usb", "permission" to granted))
            }
        }
    }

    init {
        val filter = IntentFilter(ACTION_PERMISSION)
        if (Build.VERSION.SDK_INT >= 33) {
            context.registerReceiver(permissionReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            @Suppress("UnspecifiedRegisterReceiverFlag")
            context.registerReceiver(permissionReceiver, filter)
        }
    }

    fun list(): List<Map<String, Any?>> =
        UsbSerialProber.getDefaultProber().findAllDrivers(usb).mapIndexed { i, d ->
            mapOf(
                "index" to i,
                "name" to (d.device.productName ?: d.device.deviceName),
                "vendorId" to d.device.vendorId,
                "productId" to d.device.productId,
                "driver" to d.javaClass.simpleName,
                "permission" to usb.hasPermission(d.device),
            )
        }

    /** Returns "ok", "permission" (permission dialog shown, call again) or an error message. */
    fun open(index: Int, baud: Int): String {
        close()
        val drivers = UsbSerialProber.getDefaultProber().findAllDrivers(usb)
        val driver = drivers.getOrNull(index) ?: return "No such USB device"
        if (!usb.hasPermission(driver.device)) {
            val flags = if (Build.VERSION.SDK_INT >= 31) PendingIntent.FLAG_MUTABLE else 0
            val intent = Intent(ACTION_PERMISSION).setPackage(context.packageName)
            usb.requestPermission(driver.device, PendingIntent.getBroadcast(context, 0, intent, flags))
            return "permission"
        }
        val conn = usb.openDevice(driver.device) ?: return "Cannot open USB device"
        val p = driver.ports[0]
        p.open(conn)
        p.setParameters(baud, 8, UsbSerialPort.STOPBITS_1, UsbSerialPort.PARITY_NONE)
        try {
            p.dtr = true
            p.rts = true
        } catch (_: Exception) {
        }
        port = p
        val m = SerialInputOutputManager(p, object : SerialInputOutputManager.Listener {
            override fun onNewData(data: ByteArray) {
                synchronized(lineBuf) {
                    lineBuf.append(String(data, Charsets.UTF_8))
                    while (true) {
                        val nl = lineBuf.indexOf("\n")
                        if (nl < 0) break
                        val line = lineBuf.substring(0, nl).trimEnd('\r')
                        lineBuf.delete(0, nl + 1)
                        onEvent(mapOf("type" to "usb", "line" to line))
                    }
                    if (lineBuf.length > 65536) lineBuf.setLength(0)
                }
            }

            override fun onRunError(e: Exception) {
                onEvent(mapOf("type" to "usb", "error" to (e.message ?: e.toString())))
            }
        })
        io = m
        m.start()
        return "ok"
    }

    fun write(text: String) {
        val p = port ?: throw IllegalStateException("USB not connected")
        p.write(text.toByteArray(Charsets.UTF_8), 2000)
    }

    fun close() {
        try { io?.stop() } catch (_: Exception) {}
        io = null
        try { port?.close() } catch (_: Exception) {}
        port = null
    }

    fun dispose() {
        close()
        try { context.unregisterReceiver(permissionReceiver) } catch (_: Exception) {}
    }
}
