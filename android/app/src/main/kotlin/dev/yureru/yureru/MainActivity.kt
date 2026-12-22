package dev.yureru.yureru

import android.app.PictureInPictureParams
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadataRetriever
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ResultReceiver
import android.util.Rational
import java.io.ByteArrayOutputStream
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.roundToInt
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.android.FlutterActivity
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "yureru/media_picker"
    private val audioFocusChannelName = "yureru/audio_focus"
    private var pipChannel: MethodChannel? = null
    private var audioFocusChannel: MethodChannel? = null
    private var audioFocusRequest: Any? = null
    private var audioManager: AudioManager? = null
    private val thumbnailExecutor = Executors.newFixedThreadPool(2)
    private val scrubPreviewExecutor = Executors.newSingleThreadExecutor()
    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { change ->
        audioFocusChannel?.invokeMethod("focusChanged", change)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        pipChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
        audioFocusChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            audioFocusChannelName,
        ).also { channel ->
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "request" -> requestMediaAudioFocus(result)
                    "abandon" -> result.success(abandonMediaAudioFocus())
                    else -> result.notImplemented()
                }
            }
        }
        pipChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "makeThumbnail" -> makeAndroidThumbnail(call.arguments, result)
                "setBackgroundPlayback" -> {
                    val playing = call.arguments as? Boolean ?: false
                    val serviceIntent = android.content.Intent(
                        this,
                        PlaybackForegroundService::class.java,
                    ).setAction(
                        if (playing) PlaybackForegroundService.ACTION_START
                        else PlaybackForegroundService.ACTION_STOP,
                    )
                    try {
                        if (playing && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                            startForegroundService(serviceIntent)
                        } else {
                            startService(serviceIntent)
                        }
                        result.success(true)
                    } catch (_: Exception) {
                        result.success(false)
                    }
                }
                "enterSystemPictureInPicture" -> {
                    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                        result.success(false)
                    } else {
                        try {
                            val args = call.arguments as? Map<*, *>
                            val aspectRatio = (args?.get("aspectRatio") as? Number)
                                ?.toDouble()
                                ?.takeIf { it.isFinite() && it > 0 }
                                ?.coerceIn(0.42, 2.39)
                                ?: (16.0 / 9.0)
                            val params = PictureInPictureParams.Builder()
                                .setAspectRatio(
                                    Rational((aspectRatio * 1000).roundToInt(), 1000),
                                )
                                .build()
                            result.success(enterPictureInPictureMode(params))
                        } catch (_: IllegalArgumentException) {
                            result.success(false)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "yureru/scrub_preview",
        ).setMethodCallHandler { call, result ->
            if (call.method != "frameAt") {
                result.notImplemented()
                return@setMethodCallHandler
            }
            val args = call.arguments as? Map<*, *>
            val path = args?.get("path") as? String
            val positionMs = (args?.get("positionMs") as? Number)?.toLong()
            if (path.isNullOrBlank() || positionMs == null) {
                result.success(null)
                return@setMethodCallHandler
            }
            scrubPreviewExecutor.execute {
                val frame = try {
                    extractScrubPreviewFrame(path, positionMs)
                } catch (_: Exception) {
                    null
                }
                Handler(Looper.getMainLooper()).post { result.success(frame) }
            }
        }
    }

    private fun extractScrubPreviewFrame(path: String, positionMs: Long): Map<String, Any>? {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            val frame = retriever.getFrameAtTime(
                positionMs.coerceAtLeast(0L) * 1_000L,
                MediaMetadataRetriever.OPTION_CLOSEST,
            ) ?: return null
            val maxWidth = 960
            val scaled = if (frame.width > maxWidth) {
                val height = (frame.height.toDouble() * maxWidth / frame.width)
                    .roundToInt()
                    .coerceAtLeast(1)
                Bitmap.createScaledBitmap(frame, maxWidth, height, true).also {
                    frame.recycle()
                }
            } else {
                frame
            }
            val output = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.JPEG, 82, output)
            scaled.recycle()
            return mapOf(
                "image" to output.toByteArray(),
                "positionMs" to positionMs.coerceAtLeast(0L),
            )
        } finally {
            retriever.release()
        }
    }

    private fun makeAndroidThumbnail(arguments: Any?, result: MethodChannel.Result) {
        val args = arguments as? Map<*, *>
        val path = args?.get("path") as? String
        val maxWidth = (args?.get("maxWidth") as? Number)?.toInt()?.coerceAtLeast(1) ?: 320
        if (path.isNullOrBlank()) {
            result.success(null)
            return
        }
        thumbnailExecutor.execute {
            val thumbnail = try {
                extractAndroidThumbnail(path, maxWidth)
            } catch (_: Exception) {
                null
            }
            Handler(Looper.getMainLooper()).post { result.success(thumbnail) }
        }
    }

    private fun extractAndroidThumbnail(path: String, maxWidth: Int): Map<String, Any>? {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)

            // Prefer an embedded cover when the container has one.
            val embeddedBytes = retriever.embeddedPicture
            if (embeddedBytes != null) {
                val embedded = BitmapFactory.decodeByteArray(embeddedBytes, 0, embeddedBytes.size)
                if (embedded != null) return encodeThumbnail(embedded, maxWidth, null)
            }

            val durationMs = retriever.extractMetadata(
                MediaMetadataRetriever.METADATA_KEY_DURATION,
            )?.toLongOrNull()?.coerceAtLeast(0L) ?: 0L
            val fractions = if (durationMs > 0) listOf(0.12, 0.34, 0.58, 0.82) else listOf(0.0)
            var bestBitmap: Bitmap? = null
            var bestTimeMs = 0L
            var bestScore = Double.NEGATIVE_INFINITY
            for (fraction in fractions) {
                val timeMs = (durationMs * fraction).toLong()
                val frame = try {
                    retriever.getFrameAtTime(
                        timeMs * 1_000L,
                        MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                    )
                } catch (_: Exception) {
                    null
                } ?: continue
                val score = scoreThumbnailFrame(frame)
                if (score > bestScore) {
                    bestBitmap?.recycle()
                    bestBitmap = frame
                    bestTimeMs = timeMs
                    bestScore = score
                } else {
                    frame.recycle()
                }
            }
            val selected = bestBitmap ?: return null
            return encodeThumbnail(selected, maxWidth, bestTimeMs)
        } finally {
            retriever.release()
        }
    }

    private fun scoreThumbnailFrame(bitmap: Bitmap): Double {
        val columns = 12
        val rows = 12
        var total = 0.0
        var totalSquared = 0.0
        var samples = 0
        for (row in 0 until rows) {
            val y = ((row + 0.5) * bitmap.height / rows).toInt().coerceIn(0, bitmap.height - 1)
            for (column in 0 until columns) {
                val x = ((column + 0.5) * bitmap.width / columns).toInt().coerceIn(0, bitmap.width - 1)
                val color = bitmap.getPixel(x, y)
                val luminance = 0.2126 * android.graphics.Color.red(color) +
                    0.7152 * android.graphics.Color.green(color) +
                    0.0722 * android.graphics.Color.blue(color)
                total += luminance
                totalSquared += luminance * luminance
                samples++
            }
        }
        val mean = total / samples
        val variance = (totalSquared / samples) - (mean * mean)
        val usefulExposure = 255.0 - kotlin.math.abs(mean - 128.0)
        return variance + usefulExposure * 0.15
    }

    private fun encodeThumbnail(
        bitmap: Bitmap,
        maxWidth: Int,
        timeMs: Long?,
    ): Map<String, Any> {
        val scaled = if (bitmap.width > maxWidth) {
            val height = (bitmap.height.toDouble() * maxWidth / bitmap.width).roundToInt().coerceAtLeast(1)
            Bitmap.createScaledBitmap(bitmap, maxWidth, height, true)
        } else {
            bitmap
        }
        val output = ByteArrayOutputStream()
        scaled.compress(Bitmap.CompressFormat.JPEG, 88, output)
        if (scaled !== bitmap) scaled.recycle()
        bitmap.recycle()
        val response = mutableMapOf<String, Any>("jpg" to output.toByteArray())
        if (timeMs != null) response["timeMs"] = timeMs
        return response
    }

    private fun requestMediaAudioFocus(result: MethodChannel.Result) {
        val serviceIntent = android.content.Intent(
            this,
            PlaybackForegroundService::class.java,
        ).setAction(PlaybackForegroundService.ACTION_START)
        val responseSent = AtomicBoolean(false)
        val mainHandler = Handler(Looper.getMainLooper())
        fun respondWithAudioFocus() {
            if (responseSent.compareAndSet(false, true)) {
                result.success(requestMediaAudioFocusNow())
            }
        }
        val foregroundReady = object : ResultReceiver(mainHandler) {
            override fun onReceiveResult(resultCode: Int, resultData: Bundle?) {
                if (resultCode == PlaybackForegroundService.RESULT_FOREGROUND_READY) {
                    respondWithAudioFocus()
                }
            }
        }
        serviceIntent.putExtra(
            PlaybackForegroundService.EXTRA_FOREGROUND_READY_RECEIVER,
            foregroundReady,
        )
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(serviceIntent)
            } else {
                startService(serviceIntent)
            }
            // Android 15 gates background audio focus on the foreground
            // service actually entering the foreground. Wait for the service
            // to confirm startForeground() instead of racing it with a posted
            // main-thread callback. Fall back after a bounded wait so visible
            // playback can still request focus if service startup is broken.
            mainHandler.postDelayed({ respondWithAudioFocus() }, 3_000L)
        } catch (_: Exception) {
            // A foreground-service launch failure must not mute playback
            // while the activity is visible. Android permits the foreground
            // app to request focus directly; background continuation still
            // depends on the service starting successfully.
            respondWithAudioFocus()
        }
    }

    private fun requestMediaAudioFocusNow(): Boolean {
        val manager = getSystemService(AudioManager::class.java)
        audioManager = manager
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val request = audioFocusRequest as? AudioFocusRequest
                ?: AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                    .setAudioAttributes(
                        AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_MEDIA)
                            .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                            .build(),
                    )
                    .setOnAudioFocusChangeListener(audioFocusListener)
                    .build()
                    .also { audioFocusRequest = it }
            manager.requestAudioFocus(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        } else {
            manager.requestAudioFocus(
                audioFocusListener,
                AudioManager.STREAM_MUSIC,
                AudioManager.AUDIOFOCUS_GAIN,
            ) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        }
    }

    private fun abandonMediaAudioFocus(): Boolean {
        val manager = audioManager ?: getSystemService(AudioManager::class.java)
        val abandoned = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val request = audioFocusRequest as? AudioFocusRequest ?: return true
            manager.abandonAudioFocusRequest(request) == AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        } else {
            manager.abandonAudioFocus(audioFocusListener) ==
                AudioManager.AUDIOFOCUS_REQUEST_GRANTED
        }
        if (abandoned) {
            audioFocusRequest = null
            audioManager = null
        }
        return abandoned
    }

    override fun onPictureInPictureModeChanged(
        isInPictureInPictureMode: Boolean,
        newConfig: android.content.res.Configuration,
    ) {
        super.onPictureInPictureModeChanged(isInPictureInPictureMode, newConfig)
        pipChannel?.invokeMethod("onSystemPictureInPictureChanged", isInPictureInPictureMode)
    }
}
