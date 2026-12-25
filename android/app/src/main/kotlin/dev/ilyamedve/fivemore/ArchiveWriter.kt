package dev.ilyamedve.fivemore

import android.app.Activity
import android.content.Intent
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.io.OutputStream
import java.util.UUID
import java.util.concurrent.Executors
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/** No broad storage permission. Only the user's chosen content URI receives the archive. */
class ArchiveWriter(private val activity: Activity, channel: MethodChannel) {
    private val worker = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())
    private var directory: File? = null
    private var generation = 0L
    private var picker: MethodChannel.Result? = null
    private var manifest = ""
    private var recordings = emptyList<String>()
    @Volatile private var closed = false
    private val cache = File(activity.cacheDir, "five_more_export")

    init {
        // A killed process may leave an incomplete, private working directory.
        worker.execute {
            cache.listFiles()?.filter { it.lastModified() < System.currentTimeMillis() - 86400000L }
                ?.forEach { it.deleteRecursively() }
        }
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "begin" -> execute(result) {
                    check(directory == null)
                    generation = alarmGeneration
                    directory = File(cache, UUID.randomUUID().toString()).also { check(it.mkdirs()) }
                    null
                }
                "append" -> execute(result) {
                    checkActive()
                    val file = requireNotNull(call.argument<String>("file"))
                    require(file.matches(Regex("""(event|sleep|journal|note)\.(csv|json)|settings\.json""")))
                    File(checkNotNull(directory), file).appendBytes(requireNotNull(call.argument<ByteArray>("bytes")))
                    null
                }
                "save" -> {
                    if (picker != null) {
                        result.error("busy", null, null)
                    } else try {
                        checkActive()
                        check(AlarmEngine(activity).ringing() == null)
                        manifest = requireNotNull(call.argument<String>("manifest"))
                        recordings = call.argument<List<String>>("audio").orEmpty()
                        picker = result
                        activity.startActivityForResult(Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                            addCategory(Intent.CATEGORY_OPENABLE)
                            type = "application/zip"
                            putExtra(Intent.EXTRA_TITLE, "five-more-" + java.time.LocalDate.now() + ".zip")
                        }, REQUEST)
                    } catch (_: Exception) {
                        picker = null
                        result.error("picker", null, null)
                    }
                }
                "end" -> execute(result) {
                    clear()
                    null
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun execute(result: MethodChannel.Result, job: () -> Any?) {
        if (closed) return result.error("closed",null,null)
        worker.execute {
            try {
                val value = job()
                main.post { result.success(value) }
            } catch (_: Exception) {
                main.post { result.error("export_failed",null,null) }
            }
        }
    }

    fun result(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != REQUEST) return
        val pending = picker ?: return
        picker = null
        val uri = data?.data
        if (resultCode != Activity.RESULT_OK || uri == null) return pending.success(null)
        if (uri.scheme != "content") return pending.error("invalid_destination", null, null)
        execute(pending) {
            try {
                checkActive()
                val output = activity.contentResolver.openOutputStream(uri, "w") ?: throw IOException()
                val missing = output.use { stream -> writeArchive(stream) }
                checkActive()
                missing
            } catch (failure: Exception) {
                // ACTION_CREATE_DOCUMENT creates a new document. Never touch
                // any previously existing document or an unrelated provider.
                runCatching {
                    if (android.provider.DocumentsContract.isDocumentUri(activity, uri)) {
                        android.provider.DocumentsContract.deleteDocument(activity.contentResolver, uri)
                    }
                }
                throw failure
            }
        }
    }

    private fun checkActive() {
        check(!closed && generation == alarmGeneration)
    }

    private fun writeArchive(output: OutputStream): Int {
        val missing = JSONArray()
        ZipOutputStream(output.buffered()).use { zip ->
            fun include(file: File, path: String) {
                checkActive()
                zip.putNextEntry(ZipEntry(path))
                file.inputStream().buffered().use { input ->
                    val buffer = ByteArray(64 * 1024)
                    var blocks = 0
                    while (true) {
                        if (closed) throw IOException()
                        if (++blocks % 16 == 0) checkActive()
                        val size = input.read(buffer)
                        if (size < 0) break
                        zip.write(buffer,0,size)
                    }
                }
                checkActive()
                zip.closeEntry()
            }
            val files = checkNotNull(checkNotNull(directory).listFiles())
            check(files.any { it.name == "event.json" } && files.any { it.name == "sleep.json" })
            files.sortedBy { it.name }.forEach { include(it,it.name) }
            for (name in recordings) {
                require(name.matches(Regex("""[a-fA-F0-9-]{36}\.m4a""")))
                val note = File(File(activity.filesDir,"morning_notes"),name)
                if (note.isFile) include(note,"audio/$name") else missing.put(name)
            }
            checkActive()
            zip.putNextEntry(ZipEntry("manifest.json"))
            zip.write(JSONObject(manifest).put("missingVoiceFiles",missing).toString(2).toByteArray())
            zip.closeEntry()
        }
        return missing.length()
    }

    private fun clear() {
        directory?.deleteRecursively()
        directory = null
        manifest = ""
        recordings = emptyList()
    }

    fun close() {
        closed = true
        picker?.success(null)
        picker = null
        worker.execute { clear() }
        worker.shutdown()
    }
    companion object {
        private const val REQUEST = 604
        @Volatile private var alarmGeneration = 0L
        fun interruptForAlarm() { alarmGeneration++ }
    }
}
