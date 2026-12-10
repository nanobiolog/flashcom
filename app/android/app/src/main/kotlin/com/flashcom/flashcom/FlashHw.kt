package com.flashcom.flashcom

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.view.WindowManager
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/** MethodChannel "flashcom/hw" + EventChannel "flashcom/events". */
class FlashHw(private val activity: Activity, engine: FlutterEngine) : MethodChannel.MethodCallHandler {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()
    private var sink: EventChannel.EventSink? = null
    private val emit: (Map<String, Any?>) -> Unit = { ev -> main.post { sink?.success(ev) } }

    private val player = LightPlayer(emit)
    private val camera = CameraRx(activity, engine.renderer, emit)
    private val usb = UsbSerialLink(activity, emit)
    private var pendingPermission: MethodChannel.Result? = null

    companion object {
        const val REQ_CAMERA = 4711
    }

    fun onPermissionResult(requestCode: Int, grantResults: IntArray) {
        if (requestCode != REQ_CAMERA) return
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        pendingPermission?.success(granted)
        pendingPermission = null
    }

    init {
        MethodChannel(engine.dartExecutor.binaryMessenger, "flashcom/hw").setMethodCallHandler(this)
        EventChannel(engine.dartExecutor.binaryMessenger, "flashcom/events").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                sink = events
            }

            override fun onCancel(arguments: Any?) {
                sink = null
            }
        })
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "deviceInfo" -> result.success(mapOf(
                    "manufacturer" to Build.MANUFACTURER,
                    "model" to Build.MODEL,
                    "device" to Build.DEVICE,
                    "sdk" to Build.VERSION.SDK_INT,
                    "torchMaxStrength" to TorchLight.maxStrength(activity),
                    "cameras" to camera.listCameras(),
                ))

                "requestCamera" -> {
                    if (activity.checkSelfPermission(Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
                        result.success(true)
                    } else {
                        pendingPermission?.success(false)
                        pendingPermission = result
                        activity.requestPermissions(arrayOf(Manifest.permission.CAMERA), REQ_CAMERA)
                    }
                }

                "torchPlay" -> {
                    val runs = call.argument<IntArray>("runs") ?: throw IllegalArgumentException("runs")
                    val loop = call.argument<Boolean>("loop") ?: false
                    val gap = call.argument<Int>("loopGapMs") ?: 0
                    val strength = call.argument<Int>("strength") ?: 0
                    val viaSession = call.argument<Boolean>("viaSession") ?: false
                    val onLeadUs = call.argument<Int>("onLeadUs") ?: 0
                    val light: Light = if (viaSession) camera.sessionLight else FallbackLight(TorchLight(activity, strength), camera)
                    player.play(light, runs, loop, gap, onLeadUs)
                    result.success(null)
                }

                "torchStop" -> {
                    player.stop()
                    result.success(null)
                }

                "torchLatency" -> {
                    val cycles = call.argument<Int>("cycles") ?: 10
                    worker.execute {
                        val r = try { TorchLight.latencyTest(activity, cycles) } catch (e: Exception) { mapOf("error" to e.message) }
                        main.post { result.success(r) }
                    }
                }

                "cameraStart" -> {
                    val opt = CameraOptions(
                        cameraId = call.argument<String>("cameraId"),
                        rxPtr = (call.argument<Number>("rxPtr") ?: 0).toLong(),
                        width = call.argument<Int>("width") ?: 1280,
                        height = call.argument<Int>("height") ?: 720,
                        manual = call.argument<Boolean>("manual") ?: true,
                        exposureNs = (call.argument<Number>("exposureNs") ?: 2_000_000).toLong(),
                        iso = call.argument<Int>("iso") ?: 800,
                        zoom = (call.argument<Number>("zoom") ?: 1.0).toFloat(),
                        focusInfinity = call.argument<Boolean>("focusInfinity") ?: true,
                    )
                    var done = false
                    camera.start(opt) { info, err ->
                        main.post {
                            if (done) return@post
                            done = true
                            if (err != null) result.error("camera", err, null) else result.success(info)
                        }
                    }
                }

                "cameraUpdate" -> {
                    camera.update(
                        call.argument<Boolean>("manual"),
                        call.argument<Number>("exposureNs")?.toLong(),
                        call.argument<Int>("iso"),
                        call.argument<Number>("zoom")?.toFloat(),
                        call.argument<Boolean>("focusInfinity"),
                    )
                    result.success(null)
                }

                "cameraSetRx" -> {
                    camera.setRx((call.argument<Number>("rxPtr") ?: 0).toLong())
                    result.success(null)
                }

                "cameraStop" -> {
                    if (player.isPlaying && camera.isOpen) player.stop()
                    camera.stop()
                    result.success(null)
                }

                "pushRuns" -> {
                    val ptr = (call.argument<Number>("rxPtr") ?: 0).toLong()
                    val ch = call.argument<Int>("channel") ?: 0
                    val runs = call.argument<IntArray>("runs") ?: IntArray(0)
                    if (ptr != 0L) NativeBridge.pushRuns(ptr, ch, runs, System.nanoTime())
                    result.success(null)
                }

                "usbList" -> result.success(usb.list())
                "usbOpen" -> result.success(usb.open(call.argument<Int>("index") ?: 0, call.argument<Int>("baud") ?: 921600))
                "usbWrite" -> {
                    val text = call.argument<String>("text") ?: ""
                    worker.execute {
                        val err = try { usb.write(text); null } catch (e: Exception) { e.message }
                        main.post { if (err == null) result.success(null) else result.error("usb", err, null) }
                    }
                }
                "usbClose" -> {
                    usb.close()
                    result.success(null)
                }

                "keepScreenOn" -> {
                    if (call.argument<Boolean>("on") == true) activity.window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    else activity.window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                    result.success(null)
                }

                "setBrightness" -> {
                    val v = (call.argument<Number>("value") ?: -1.0).toFloat()
                    val lp = activity.window.attributes
                    lp.screenBrightness = if (v < 0) WindowManager.LayoutParams.BRIGHTNESS_OVERRIDE_NONE else v.coerceIn(0.01f, 1f)
                    activity.window.attributes = lp
                    result.success(null)
                }

                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            result.error("flashcom", e.message ?: e.toString(), null)
        }
    }

    fun dispose() {
        player.stop()
        camera.stop()
        usb.dispose()
        worker.shutdown()
    }
}

/**
 * Uses the real torch; if the flash's camera is busy (opened by us for receiving),
 * switches to driving the flash through the open capture session.
 */
class FallbackLight(private val torch: TorchLight, private val camera: CameraRx) : Light {
    private var useSession = false

    override fun set(on: Boolean) {
        if (!useSession) {
            try {
                torch.set(on)
                return
            } catch (e: Exception) {
                if (!camera.isOpen) throw e
                useSession = true
            }
        }
        camera.sessionLight.set(on)
    }
}
