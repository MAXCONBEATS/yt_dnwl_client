package com.example.yt_share_downloader

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.provider.DocumentsContract
import androidx.documentfile.provider.DocumentFile
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import com.yausername.youtubedl_android.YoutubeDLResponse
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import org.json.JSONObject

class MainActivity : FlutterActivity() {
    companion object {
        private const val FOLDER_PICK_REQUEST = 48291
    }

    private val channelName = "yt_share_downloader/local_python"
    private val executor = Executors.newSingleThreadExecutor()
    private val processIdsByTaskId = ConcurrentHashMap<String, String>()
    @Volatile private var engineInitialized = false
    @Volatile private var ffmpegInitialized = false
    @Volatile private var ffmpegInitError: String? = null
    private val engineInitLock = Any()
    @Volatile private var ytDlpPrepared = false
    private val ytDlpPrepareLock = Any()

    private var pendingFolderPickerResult: MethodChannel.Result? = null

    private fun launchFolderPicker() {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION
            )
        }
        startActivityForResult(intent, FOLDER_PICK_REQUEST)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != FOLDER_PICK_REQUEST) return

        val pending = pendingFolderPickerResult
        pendingFolderPickerResult = null
        if (pending == null) return

        if (resultCode != Activity.RESULT_OK || data?.data == null) {
            pending.success(null)
            return
        }
        handlePickedFolderUri(data.data!!, pending)
    }

    private fun handlePickedFolderUri(uri: Uri, pending: MethodChannel.Result) {
        try {
            contentResolver.takePersistableUriPermission(
                uri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION
            )
            val tree = DocumentFile.fromTreeUri(this, uri)
            if (tree == null || !tree.canWrite()) {
                pending.success(
                    mapOf(
                        "ok" to false,
                        "error" to "Нет доступа на запись в выбранную папку"
                    )
                )
                return
            }
            val pathHint = getPathHintFromTreeUri(uri)
            pending.success(
                mapOf(
                    "ok" to true,
                    "uri" to uri.toString(),
                    "label" to (tree.name ?: pathHint),
                    "pathHint" to pathHint
                )
            )
        } catch (e: Exception) {
            pending.error("PICK_ERROR", e.message, null)
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickDownloadFolder" -> {
                        pendingFolderPickerResult = result
                        launchFolderPicker()
                    }
                    "validateDownloadFolder" -> {
                        val uri = call.argument<String>("destinationUri")
                        val path = call.argument<String>("destinationDirectory")
                        result.success(validateDownloadFolder(uri, path))
                    }
                    "getDefaultDownloadDir" -> {
                        val dir = resolveTargetDir(null)
                        result.success(mapOf("path" to dir.absolutePath))
                    }
                    "openFileFolder" -> {
                        val filePath = call.argument<String>("filePath")
                        val treeUri = call.argument<String>("treeUri")
                        result.success(openFileFolder(filePath, treeUri))
                    }
                    "downloadWithYtDlp" -> {
                        val taskId = call.argument<String>("taskId") ?: "unknown"
                        val url = call.argument<String>("url") ?: ""
                        val format = call.argument<String>("format") ?: "video"
                        val destinationDirectory = call.argument<String>("destinationDirectory")
                        val destinationUri = call.argument<String>("destinationUri")

                        executor.execute {
                            try {
                                val response = executeDownload(
                                    taskId = taskId,
                                    url = url,
                                    format = format,
                                    destinationDirectory = destinationDirectory,
                                    destinationUri = destinationUri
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

    private fun validateDownloadFolder(uri: String?, path: String?): Map<String, Any> {
        val trimmedUri = uri?.trim().orEmpty()
        if (trimmedUri.startsWith("content://")) {
            val tree = DocumentFile.fromTreeUri(this, Uri.parse(trimmedUri))
            return mapOf("ok" to (tree != null && tree.canWrite()))
        }
        val trimmedPath = path?.trim().orEmpty()
        if (trimmedPath.isNotEmpty()) {
            val dir = File(trimmedPath)
            val ok = (dir.exists() || dir.mkdirs()) && dir.canWrite()
            return mapOf("ok" to ok)
        }
        return mapOf("ok" to false)
    }

    private fun getPathHintFromTreeUri(uri: Uri): String {
        return try {
            val docId = DocumentsContract.getTreeDocumentId(uri)
            val parts = docId.split(":", limit = 2)
            if (parts.size == 2) parts[1] else docId
        } catch (_: Exception) {
            uri.lastPathSegment ?: "Выбранная папка"
        }
    }

    private fun openFileFolder(filePath: String?, treeUri: String?): Boolean {
        return try {
            val fileUri = filePath?.trim()?.takeIf { it.startsWith("content://") }?.let(Uri::parse)
            val resolvedTree = resolveTreeUri(treeUri, fileUri) ?: return false
            launchFolderIntent(resolvedTree, fileUri)
        } catch (_: Exception) {
            false
        }
    }

    private fun resolveTreeUri(treeUri: String?, fileUri: Uri?): Uri? {
        val trimmedTree = treeUri?.trim().orEmpty()
        if (trimmedTree.startsWith("content://")) {
            return Uri.parse(trimmedTree)
        }
        if (fileUri != null) {
            val path = fileUri.toString()
            val treeFromPath = path.substringBefore("/document/")
            if (treeFromPath.contains("/tree/")) {
                return Uri.parse(treeFromPath)
            }
            extractTreeUriFromDocumentUri(fileUri)?.let { return it }
        }
        return null
    }

    private fun extractTreeUriFromDocumentUri(fileUri: Uri): Uri? {
        if (fileUri.authority != "com.android.externalstorage.documents") return null
        return try {
            val docId = DocumentsContract.getDocumentId(fileUri)
            val treeDocId = if (docId.contains('/')) docId.substringBefore('/') else docId
            if (treeDocId.isBlank()) return null
            DocumentsContract.buildTreeDocumentUri(fileUri.authority!!, treeDocId)
        } catch (_: Exception) {
            null
        }
    }

    private fun buildFolderIntents(treeUri: Uri, highlightFile: Uri?): List<Intent> {
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
            Intent.FLAG_ACTIVITY_NEW_TASK

        val folderDocUri = try {
            val treeDocId = DocumentsContract.getTreeDocumentId(treeUri)
            DocumentsContract.buildDocumentUriUsingTree(treeUri, treeDocId)
        } catch (_: Exception) {
            treeUri
        }

        val intents = mutableListOf<Intent>()

        intents += Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(folderDocUri, DocumentsContract.Document.MIME_TYPE_DIR)
            addFlags(flags)
            if (highlightFile != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                putExtra(DocumentsContract.EXTRA_INITIAL_URI, highlightFile)
            }
        }

        intents += Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(treeUri, DocumentsContract.Document.MIME_TYPE_DIR)
            addFlags(flags)
            if (highlightFile != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                putExtra(DocumentsContract.EXTRA_INITIAL_URI, highlightFile)
            }
        }

        return intents
    }

    private fun launchFolderIntent(treeUri: Uri, highlightFile: Uri? = null): Boolean {
        val intents = buildFolderIntents(treeUri, highlightFile)
        for (intent in intents) {
            if (intent.resolveActivity(packageManager) == null) continue
            try {
                startActivity(intent)
                return true
            } catch (_: Exception) {
            }
        }
        return try {
            startActivity(Intent.createChooser(intents.first(), "Открыть папку"))
            true
        } catch (_: Exception) {
            false
        }
    }

    private fun executeDownload(
        taskId: String,
        url: String,
        format: String,
        destinationDirectory: String?,
        destinationUri: String?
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

        val safTreeUri = destinationUri?.trim()?.takeIf { it.startsWith("content://") }?.let(Uri::parse)
        if (safTreeUri != null) {
            val tree = DocumentFile.fromTreeUri(this, safTreeUri)
            if (tree == null || !tree.canWrite()) {
                return JSONObject().apply {
                    put("ok", false)
                    put("error", "Нет доступа к выбранной папке. Выберите папку заново.")
                }
            }
        }

        val workDir = if (safTreeUri != null) {
            File(applicationContext.cacheDir, "yt_downloads").apply { mkdirs() }
        } else {
            resolveTargetDir(destinationDirectory)
        }
        val outTemplate = if (isMp3) {
            File(workDir, "%(title).180B.mp3").absolutePath
        } else {
            File(workDir, "%(title).180B.%(ext)s").absolutePath
        }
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
                    val payload = extractPayload(response.out)
                    if (payload.optBoolean("ok")) {
                        val resolvedFile = resolveSourceFile(workDir, payload, isMp3)
                        if (resolvedFile != null) {
                            payload.put("filePath", resolvedFile.absolutePath)
                            payload.put("sizeBytes", resolvedFile.length())
                        }
                        if (safTreeUri != null) {
                            return movePayloadToSafTree(payload, safTreeUri, isMp3, workDir)
                        }
                    }
                    return payload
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

    private fun resolveSourceFile(workDir: File, payload: JSONObject, isMp3: Boolean): File? {
        val preferredExt = if (isMp3) "mp3" else "mp4"
        val pathFromJson = payload.optString("filePath", "").takeIf { it.isNotBlank() }
        if (pathFromJson != null) {
            val direct = File(pathFromJson)
            if (direct.exists() && direct.isFile) return direct
            val parent = direct.parentFile ?: workDir
            val withPreferredExt = File(parent, "${direct.nameWithoutExtension}.$preferredExt")
            if (withPreferredExt.exists()) return withPreferredExt
        }

        val title = payload.optString("title", "")
        val files = workDir.listFiles()
            ?.filter { it.isFile }
            ?.sortedByDescending { it.lastModified() }
            .orEmpty()
        val byExt = files.filter { it.extension.equals(preferredExt, ignoreCase = true) }
        if (title.isNotBlank()) {
            val titleHint = title.take(40)
            byExt.firstOrNull { it.nameWithoutExtension.contains(titleHint, ignoreCase = true) }?.let { return it }
        }
        if (byExt.isNotEmpty()) return byExt.first()
        return files.firstOrNull { it.extension.equals(preferredExt, ignoreCase = true) }
    }

    private fun movePayloadToSafTree(
        payload: JSONObject,
        treeUri: Uri,
        isMp3: Boolean,
        workDir: File
    ): JSONObject {
        val sourceFile = resolveSourceFile(workDir, payload, isMp3)
            ?: return JSONObject().apply {
                put("ok", false)
                put("error", "Временный файл не найден после загрузки")
            }

        val tree = DocumentFile.fromTreeUri(this, treeUri)
            ?: return JSONObject().apply {
                put("ok", false)
                put("error", "Не удалось открыть выбранную папку")
            }

        val mimeType = if (isMp3) "audio/mpeg" else "video/mp4"
        val fileName = sourceFile.name
        tree.findFile(fileName)?.delete()
        val baseName = fileName.substringBeforeLast('.', fileName)
        val dest = tree.createFile(mimeType, baseName)
            ?: return JSONObject().apply {
                put("ok", false)
                put("error", "Не удалось создать файл в выбранной папке")
            }

        return try {
            contentResolver.openOutputStream(dest.uri)?.use { output ->
                sourceFile.inputStream().use { input -> input.copyTo(output) }
            } ?: return JSONObject().apply {
                put("ok", false)
                put("error", "Не удалось записать файл в выбранную папку")
            }
            val sizeBytes = sourceFile.length()
            sourceFile.delete()
            val displayPath = "${getPathHintFromTreeUri(treeUri)}/$fileName"
            JSONObject().apply {
                put("ok", true)
                put("title", payload.opt("title"))
                put("filePath", dest.uri.toString())
                put("folderUri", treeUri.toString())
                put("displayPath", displayPath)
                put("sizeBytes", sizeBytes)
            }
        } catch (e: Exception) {
            JSONObject().apply {
                put("ok", false)
                put("error", "Ошибка копирования в папку: ${e.message}")
            }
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
                YoutubeDL.getInstance().updateYoutubeDL(application, YoutubeDL.UpdateChannel._NIGHTLY)
            } catch (_: Exception) {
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
        val primary = if (preferred.isNotEmpty() && !preferred.startsWith("content://")) {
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
