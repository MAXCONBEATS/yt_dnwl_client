package com.example.yt_share_downloader

import java.io.File
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import org.json.JSONObject
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import com.yausername.youtubedl_android.YoutubeDLResponse
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private val channelName = "yt_share_downloader/local_python"
    private val executor = Executors.newSingleThreadExecutor()
    private val processIdsByTaskId = ConcurrentHashMap<String, String>()
    @Volatile private var engineInitialized = false
    @Volatile private var ffmpegInitialized = false
    @Volatile private var ffmpegInitError: String? = null
    private val engineInitLock = Any()
    @Volatile private var ytDlpPrepared = false
    private val ytDlpPrepareLock = Any()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "downloadWithYtDlp" -> {
                        val taskId = call.argument<String>("taskId") ?: "unknown"
                        val url = call.argument<String>("url") ?: ""
                        val format = call.argument<String>("format") ?: "video"
                        val destinationDirectory = call.argument<String>("destinationDirectory")

                        executor.execute {
                            try {
                                val response = executeDownload(
                                    taskId = taskId,
                                    url = url,
                                    format = format,
                                    destinationDirectory = destinationDirectory
                                )
                                runOnUiThread { result.success(response.toString()) }
                            } catch (e: Exception) {
                                runOnUiThread { result.error("PYTHON_ERROR", e.message, null) }
                            }
                        }
                    }
                    "cancelDownload" -> {
                        try {
                            val taskId = call.argument<String>("taskId") ?: "unknown"
                            val processId = processIdsByTaskId.remove(taskId)
                            if (!processId.isNullOrBlank()) {
                                YoutubeDL.getInstance().destroyProcessById(processId)
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("CANCEL_ERROR", e.message, null)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun executeDownload(
        taskId: String,
        url: String,
        format: String,
        destinationDirectory: String?
    ): JSONObject {
        val initError = ensureEngineInitialized()
        if (initError != null) {
            return JSONObject().apply {
                put("ok", false)
                put("error", initError)
            }
        }
        val isMp3 = format.lowercase(Locale.getDefault()) == "mp3"
        if (isMp3 && !ffmpegInitialized) {
            val ffmpegError = ffmpegInitError ?: "ffmpeg недоступен на этом устройстве"
            return JSONObject().apply {
                put("ok", false)
                put("error", "MP3 недоступен: $ffmpegError")
            }
        }
        ensureYoutubeDlPrepared()
        val targetDir = resolveTargetDir(destinationDirectory)
        val outTemplate = File(targetDir, "%(title).180B.%(ext)s").absolutePath
        val processId = "task_$taskId"
        processIdsByTaskId[taskId] = processId

        return try {
            val attempts = if (isMp3) {
                listOf(
                    buildRequest(
                        url,
                        outTemplate,
                        isMp3 = true,
                        formatSelector = "bestaudio[ext=m4a]/bestaudio",
                        playerClient = "default,tv_simply"
                    ),
                    buildRequest(
                        url,
                        outTemplate,
                        isMp3 = true,
                        formatSelector = "bestaudio[protocol=m3u8_native]/bestaudio",
                        playerClient = "web_safari"
                    ),
                    buildRequest(
                        url,
                        outTemplate,
                        isMp3 = true,
                        formatSelector = "worstaudio/bestaudio",
                        playerClient = "default,tv_simply"
                    ),
                )
            } else {
                listOf(
                    buildRequest(
                        url,
                        outTemplate,
                        isMp3 = false,
                        formatSelector = "best[ext=mp4]/best",
                        playerClient = "default,tv_simply"
                    )
                )
            }

            var lastError = "Ошибка выполнения yt-dlp"
            for (request in attempts) {
                val response: YoutubeDLResponse = YoutubeDL.getInstance().execute(request, processId)
                if (response.exitCode == 0) {
                    return extractPayload(response.out)
                }
                val details = response.out.trim()
                lastError = if (details.isNotBlank()) details else "yt-dlp завершился с кодом ${response.exitCode}"
                if (!isRetriableAudioError(lastError)) {
                    break
                }
                if (!isMp3) {
                    break
                }
            }
            JSONObject().apply {
                put("ok", false)
                put("error", lastError)
            }
        } catch (e: Exception) {
            JSONObject().apply {
                put("ok", false)
                put("error", e.message ?: "Ошибка выполнения yt-dlp")
            }
        } finally {
            processIdsByTaskId.remove(taskId)
        }
    }

    private fun ensureEngineInitialized(): String? {
        if (engineInitialized) return null
        synchronized(engineInitLock) {
            if (engineInitialized) return null
            return try {
                YoutubeDL.getInstance().init(application)
                try {
                    FFmpeg.getInstance().init(application)
                    ffmpegInitialized = true
                    ffmpegInitError = null
                } catch (ffmpegError: Throwable) {
                    ffmpegInitialized = false
                    ffmpegInitError = ffmpegError.message ?: ffmpegError.javaClass.simpleName
                }
                engineInitialized = true
                null
            } catch (e: Throwable) {
                "Не удалось инициализировать yt-dlp: ${e.message ?: e.javaClass.simpleName}"
            }
        }
    }

    private fun ensureYoutubeDlPrepared() {
        if (ytDlpPrepared) return
        synchronized(ytDlpPrepareLock) {
            if (ytDlpPrepared) return
            try {
                // Nightly often gets YouTube extractor fixes earlier than stable.
                YoutubeDL.getInstance().updateYoutubeDL(application, YoutubeDL.UpdateChannel._NIGHTLY)
            } catch (_: Exception) {
                // Keep working with bundled version if update is unavailable.
            } finally {
                ytDlpPrepared = true
            }
        }
    }

    private fun buildRequest(
        url: String,
        outTemplate: String,
        isMp3: Boolean,
        formatSelector: String,
        playerClient: String
    ): YoutubeDLRequest {
        return YoutubeDLRequest(url).apply {
            addOption("--no-playlist")
            addOption("--no-update")
            addOption("--socket-timeout", "20")
            addOption("--retries", "10")
            addOption("--extractor-retries", "10")
            addOption("--fragment-retries", "10")
            addOption("--retry-sleep", "fragment:exp=1:20")
            addOption("--no-check-certificate")
            addOption("--force-ipv4")
            addOption("--extractor-args", "youtube:player_client=$playerClient")
            addOption("-f", formatSelector)
            if (isMp3) {
                addOption("-x")
                addOption("--audio-format", "mp3")
                addOption("--audio-quality", "0")
            }
            addOption("-o", outTemplate)
            addOption("--print-json")
            addOption("--no-progress")
        }
    }

    private fun isRetriableAudioError(message: String): Boolean {
        val lower = message.lowercase(Locale.getDefault())
        return lower.contains("sabr") ||
            lower.contains("missing a url") ||
            lower.contains("download of") ||
            lower.contains("read,") ||
            lower.contains("fragment") ||
            lower.contains("http error")
    }

    private fun resolveTargetDir(destinationDirectory: String?): File {
        val preferred = destinationDirectory?.trim().orEmpty()
        val primary = if (preferred.isNotEmpty()) {
            File(preferred)
        } else {
            val publicDownload = File("/storage/emulated/0/Download/YtShareDownloader")
            if (publicDownload.parentFile?.exists() == true) publicDownload
            else File(getExternalFilesDir(null), "downloads")
        }
        if ((primary.exists() || primary.mkdirs()) && primary.canWrite()) {
            return primary
        }
        val fallback = File(getExternalFilesDir(null), "downloads")
        if (!fallback.exists()) {
            fallback.mkdirs()
        }
        return fallback
    }

    private fun extractPayload(stdoutText: String): JSONObject {
        val jsonLines = stdoutText
            .split(Regex("[\\r\\n]+"))
            .map { it.trim() }
            .filter { it.startsWith("{") && it.endsWith("}") }
        if (jsonLines.isEmpty()) {
            return JSONObject().apply {
                put("ok", false)
                put("error", "Не удалось разобрать ответ yt-dlp")
            }
        }
        return try {
            val info = JSONObject(jsonLines.last())
            val title = info.optString("title", "")
            var filePath: String? = null
            var sizeBytes: Long? = null
            val requested = info.optJSONArray("requested_downloads")
            if (requested != null && requested.length() > 0) {
                val first = requested.optJSONObject(0)
                if (first != null) {
                    filePath = first.optString("filepath", null)
                    if (first.has("filesize")) {
                        sizeBytes = first.optLong("filesize")
                    }
                }
            }
            if (filePath.isNullOrBlank()) {
                filePath = info.optString("_filename", null)
            }
            if (sizeBytes == null && info.has("filesize")) {
                sizeBytes = info.optLong("filesize")
            }
            JSONObject().apply {
                put("ok", true)
                put("title", if (title.isBlank()) JSONObject.NULL else title)
                put("filePath", if (filePath.isNullOrBlank()) JSONObject.NULL else filePath)
                put("sizeBytes", sizeBytes ?: JSONObject.NULL)
            }
        } catch (_: Exception) {
            JSONObject().apply {
                put("ok", false)
                put("error", "Не удалось разобрать JSON результата")
            }
        }
    }
}
