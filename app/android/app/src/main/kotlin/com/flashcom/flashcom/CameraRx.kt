package com.flashcom.flashcom

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.SurfaceTexture
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.media.ImageReader
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.util.Range
import android.util.Size
import android.view.Surface
import io.flutter.view.TextureRegistry
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

data class CameraOptions(
    val cameraId: String?,
    val rxPtr: Long,
    val width: Int,
    val height: Int,
    val manual: Boolean,
    val exposureNs: Long,
    val iso: Int,
    val zoom: Float,
    val focusInfinity: Boolean,
)

/**
 * Camera2 receiver: highest frame rate the YUV stream supports, manual exposure /
 * ISO, focus at infinity, OIS on, EIS off. Every luma plane goes straight to the
 * native core (zero copy). Also offers torch control through the open session for
 * the single-phone optical self test.
 */
class CameraRx(
    private val context: Context,
    private val textures: TextureRegistry,
    private val onEvent: (Map<String, Any?>) -> Unit,
) {
    private val cm = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager
    private var thread: HandlerThread? = null
    private var handler: Handler? = null
    private var device: CameraDevice? = null
    private var session: CameraCaptureSession? = null
    private var reader: ImageReader? = null
    private var texture: TextureRegistry.SurfaceTextureEntry? = null
    private var previewSurface: Surface? = null
    private var builder: CaptureRequest.Builder? = null
    private var chars: CameraCharacteristics? = null
    @Volatile private var rxPtr: Long = 0
    @Volatile private var torchOn = false
    private var frames = 0L
    private var lastReport = 0L

    val isOpen get() = device != null

    fun listCameras(): List<Map<String, Any?>> = cm.cameraIdList.map { id ->
        val c = cm.getCameraCharacteristics(id)
        val facing = when (c.get(CameraCharacteristics.LENS_FACING)) {
            CameraCharacteristics.LENS_FACING_BACK -> "back"
            CameraCharacteristics.LENS_FACING_FRONT -> "front"
            else -> "external"
        }
        val focal = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.maxOrNull()
        val caps = c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES) ?: IntArray(0)
        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)
        val sizes = map?.getOutputSizes(ImageFormat.YUV_420_888) ?: emptyArray()
        val small = sizes.filter { it.width <= 1920 }.maxByOrNull { it.width * it.height }
        val maxFps = small?.let { s ->
            val d = map!!.getOutputMinFrameDuration(ImageFormat.YUV_420_888, s)
            if (d > 0) 1e9 / d else null
        }
        val zoomMax = if (Build.VERSION.SDK_INT >= 30) c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)?.upper
        else c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM)
        mapOf(
            "id" to id,
            "facing" to facing,
            "focalMm" to focal?.toDouble(),
            "hasFlash" to (c.get(CameraCharacteristics.FLASH_INFO_AVAILABLE) == true),
            "manual" to caps.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR),
            "maxFps" to maxFps,
            "zoomMax" to zoomMax?.toDouble(),
            "isoRange" to c.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)?.let { listOf(it.lower, it.upper) },
            "exposureRange" to c.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)?.let { listOf(it.lower, it.upper) },
        )
    }

    /** Picks the back camera with the longest focal length (telephoto) by default. */
    private fun defaultCamera(): String {
        var best: String? = null
        var bestFocal = -1f
        for (id in cm.cameraIdList) {
            val c = cm.getCameraCharacteristics(id)
            if (c.get(CameraCharacteristics.LENS_FACING) != CameraCharacteristics.LENS_FACING_BACK) continue
            val f = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_FOCAL_LENGTHS)?.maxOrNull() ?: 0f
            if (best == null) { best = id; bestFocal = f }
            else if (f > bestFocal) { best = id; bestFocal = f }
        }
        return best ?: cm.cameraIdList.first()
    }

    @SuppressLint("MissingPermission")
    fun start(opt: CameraOptions, result: (Map<String, Any?>?, String?) -> Unit) {
        stop()
        val id = opt.cameraId ?: defaultCamera()
        val c = cm.getCameraCharacteristics(id)
        chars = c
        rxPtr = opt.rxPtr
        val ht = HandlerThread("flashcom-cam").apply { start() }
        thread = ht
        val h = Handler(ht.looper)
        handler = h

        val map = c.get(CameraCharacteristics.SCALER_STREAM_CONFIGURATION_MAP)!!
        val size = chooseSize(map.getOutputSizes(ImageFormat.YUV_420_888), opt.width, opt.height)
        val minFrame = map.getOutputMinFrameDuration(ImageFormat.YUV_420_888, size)
        val maxFps = if (minFrame > 0) 1e9 / minFrame else 30.0

        val r = ImageReader.newInstance(size.width, size.height, ImageFormat.YUV_420_888, 4)
        reader = r
        r.setOnImageAvailableListener({ ir ->
            val img = try { ir.acquireLatestImage() } catch (e: Exception) { null } ?: return@setOnImageAvailableListener
            try {
                val p = img.planes[0]
                val ptr = rxPtr
                if (ptr != 0L) NativeBridge.processFrame(ptr, p.buffer, img.width, img.height, p.rowStride, img.timestamp)
                frames++
                val now = System.nanoTime()
                if (now - lastReport > 1_000_000_000L) {
                    onEvent(mapOf("type" to "camera", "frames" to frames))
                    lastReport = now
                }
            } finally {
                img.close()
            }
        }, h)

        val tex = textures.createSurfaceTexture()
        texture = tex
        val st: SurfaceTexture = tex.surfaceTexture()
        st.setDefaultBufferSize(size.width, size.height)
        val ps = Surface(st)
        previewSurface = ps

        try {
            cm.openCamera(id, object : CameraDevice.StateCallback() {
                override fun onOpened(d: CameraDevice) {
                    device = d
                    try {
                        @Suppress("DEPRECATION")
                        d.createCaptureSession(listOf(r.surface, ps), object : CameraCaptureSession.StateCallback() {
                            override fun onConfigured(s: CameraCaptureSession) {
                                session = s
                                val b = d.createCaptureRequest(CameraDevice.TEMPLATE_PREVIEW)
                                b.addTarget(r.surface)
                                b.addTarget(ps)
                                builder = b
                                applySettings(opt, minFrame)
                                result(mapOf(
                                    "textureId" to tex.id(),
                                    "cameraId" to id,
                                    "width" to size.width,
                                    "height" to size.height,
                                    "maxFps" to maxFps,
                                    "sensorOrientation" to (c.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90),
                                ), null)
                            }

                            override fun onConfigureFailed(s: CameraCaptureSession) {
                                result(null, "Camera session configuration failed")
                            }
                        }, h)
                    } catch (e: Exception) {
                        result(null, e.message)
                    }
                }

                override fun onDisconnected(d: CameraDevice) {
                    d.close()
                    device = null
                }

                override fun onError(d: CameraDevice, error: Int) {
                    d.close()
                    device = null
                    result(null, "Camera error $error")
                }
            }, h)
        } catch (e: Exception) {
            result(null, e.message)
        }
    }

    private fun chooseSize(sizes: Array<Size>, w: Int, h: Int): Size {
        // Prefer the requested size; otherwise the closest 16:9 / 4:3 size not larger than 1920 wide.
        sizes.firstOrNull { it.width == w && it.height == h }?.let { return it }
        return sizes.filter { it.width <= 1920 }
            .minByOrNull { abs(it.width * it.height - w * h) } ?: sizes.first()
    }

    private var lastOpt: CameraOptions? = null
    private var lastMinFrame = 0L

    private fun applySettings(opt: CameraOptions, minFrame: Long) {
        lastOpt = opt
        lastMinFrame = minFrame
        val b = builder ?: return
        val c = chars ?: return
        val caps = c.get(CameraCharacteristics.REQUEST_AVAILABLE_CAPABILITIES) ?: IntArray(0)
        val manualOk = caps.contains(CameraMetadata.REQUEST_AVAILABLE_CAPABILITIES_MANUAL_SENSOR)

        b.set(CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE, CaptureRequest.CONTROL_VIDEO_STABILIZATION_MODE_OFF)
        val ois = c.get(CameraCharacteristics.LENS_INFO_AVAILABLE_OPTICAL_STABILIZATION)
        if (ois != null && ois.contains(CameraMetadata.LENS_OPTICAL_STABILIZATION_MODE_ON)) {
            b.set(CaptureRequest.LENS_OPTICAL_STABILIZATION_MODE, CameraMetadata.LENS_OPTICAL_STABILIZATION_MODE_ON)
        }
        val minFocus = c.get(CameraCharacteristics.LENS_INFO_MINIMUM_FOCUS_DISTANCE) ?: 0f
        if (opt.focusInfinity && minFocus > 0f) {
            b.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_OFF)
            b.set(CaptureRequest.LENS_FOCUS_DISTANCE, 0f)
        } else {
            b.set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
        }

        if (opt.manual && manualOk) {
            val er = c.get(CameraCharacteristics.SENSOR_INFO_EXPOSURE_TIME_RANGE)
            val ir = c.get(CameraCharacteristics.SENSOR_INFO_SENSITIVITY_RANGE)
            val exp = er?.let { max(it.lower, min(it.upper, min(opt.exposureNs, minFrame.coerceAtLeast(1)))) } ?: opt.exposureNs
            val iso = ir?.let { max(it.lower, min(it.upper, opt.iso)) } ?: opt.iso
            b.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_OFF)
            b.set(CaptureRequest.SENSOR_EXPOSURE_TIME, exp)
            b.set(CaptureRequest.SENSOR_SENSITIVITY, iso)
            b.set(CaptureRequest.SENSOR_FRAME_DURATION, minFrame)
        } else {
            b.set(CaptureRequest.CONTROL_AE_MODE, CaptureRequest.CONTROL_AE_MODE_ON)
            val ranges = c.get(CameraCharacteristics.CONTROL_AE_AVAILABLE_TARGET_FPS_RANGES) ?: emptyArray()
            val best = ranges.maxWithOrNull(compareBy<Range<Int>>({ it.upper }, { it.lower }))
            if (best != null) b.set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, best)
        }
        setZoom(b, c, opt.zoom)
        b.set(CaptureRequest.FLASH_MODE, if (torchOn) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF)
        try {
            session?.setRepeatingRequest(b.build(), null, handler)
        } catch (e: Exception) {
            onEvent(mapOf("type" to "camera", "error" to e.message))
        }
    }

    private fun setZoom(b: CaptureRequest.Builder, c: CameraCharacteristics, zoom: Float) {
        if (Build.VERSION.SDK_INT >= 30) {
            val r = c.get(CameraCharacteristics.CONTROL_ZOOM_RATIO_RANGE)
            if (r != null) {
                b.set(CaptureRequest.CONTROL_ZOOM_RATIO, max(r.lower, min(r.upper, zoom)))
                return
            }
        }
        val active = c.get(CameraCharacteristics.SENSOR_INFO_ACTIVE_ARRAY_SIZE) ?: return
        val maxZ = c.get(CameraCharacteristics.SCALER_AVAILABLE_MAX_DIGITAL_ZOOM) ?: 1f
        val z = max(1f, min(maxZ, zoom))
        val w = (active.width() / z).toInt()
        val h = (active.height() / z).toInt()
        val x = (active.width() - w) / 2
        val y = (active.height() - h) / 2
        b.set(CaptureRequest.SCALER_CROP_REGION, Rect(x, y, x + w, y + h))
    }

    fun update(manual: Boolean?, exposureNs: Long?, iso: Int?, zoom: Float?, focusInfinity: Boolean?) {
        val o = lastOpt ?: return
        val n = o.copy(
            manual = manual ?: o.manual,
            exposureNs = exposureNs ?: o.exposureNs,
            iso = iso ?: o.iso,
            zoom = zoom ?: o.zoom,
            focusInfinity = focusInfinity ?: o.focusInfinity,
        )
        handler?.post { applySettings(n, lastMinFrame) }
    }

    fun setRx(ptr: Long) {
        rxPtr = ptr
    }

    /** Torch through the capture session (works while this camera is open). */
    val sessionLight = Light { on ->
        torchOn = on
        val b = builder ?: return@Light
        b.set(CaptureRequest.FLASH_MODE, if (on) CaptureRequest.FLASH_MODE_TORCH else CaptureRequest.FLASH_MODE_OFF)
        try {
            session?.setRepeatingRequest(b.build(), null, handler)
        } catch (_: Exception) {
        }
    }

    fun stop() {
        rxPtr = 0
        torchOn = false
        try { session?.close() } catch (_: Exception) {}
        session = null
        try { device?.close() } catch (_: Exception) {}
        device = null
        reader?.close()
        reader = null
        previewSurface?.release()
        previewSurface = null
        texture?.release()
        texture = null
        thread?.quitSafely()
        thread = null
        handler = null
        builder = null
    }
}
