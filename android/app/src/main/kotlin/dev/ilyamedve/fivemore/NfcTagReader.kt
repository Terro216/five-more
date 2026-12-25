package dev.ilyamedve.fivemore

import android.app.Activity
import android.content.Intent
import android.nfc.NfcAdapter
import android.nfc.NfcManager
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import io.flutter.plugin.common.MethodChannel
import java.security.MessageDigest

internal object TagFingerprint {
    fun of(id: ByteArray?): String? {
        if (id == null || id.isEmpty()) return null
        return MessageDigest.getInstance("SHA-256").digest(id)
            .joinToString("") { "%02x".format(it.toInt() and 255) }
    }
}

/** One foreground scan, scoped to a single screen and cancelled on pause.
 * Never read NDEF records or put the raw identifier on the method channel.
 */
class NfcTagReader(private val activity: Activity, channel: MethodChannel) {
    private val handler = Handler(Looper.getMainLooper())
    private var reader: NfcAdapter? = null
    private var pending: MethodChannel.Result? = null
    private var owner: String? = null
    private var foreground = false

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "scan" -> scan(call.arguments as String, result)
                "stop" -> {
                    if (owner == call.arguments) finish(null)
                    result.success(null)
                }
                "settings" -> result.success(runCatching {
                    activity.startActivity(Intent(Settings.ACTION_NFC_SETTINGS))
                }.isSuccess)
                else -> result.notImplemented()
            }
        }
    }

    fun resume() { foreground = true }
    fun pause() {
        foreground = false
        finish(null)
    }

    private fun scan(request: String, result: MethodChannel.Result) {
        if (!foreground || pending != null) {
            result.error("busy", null, null)
            return
        }
        owner = request
        pending = result
        try {
            val adapter = activity.getSystemService(NfcManager::class.java)?.defaultAdapter
            if (adapter == null) return finish(null, "unavailable")
            if (!adapter.isEnabled) return finish(null, "disabled")
            reader = adapter
            val flags = NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
                NfcAdapter.FLAG_READER_NFC_F or NfcAdapter.FLAG_READER_NFC_V or
                NfcAdapter.FLAG_READER_SKIP_NDEF_CHECK
            adapter.enableReaderMode(activity, { tag ->
                val fingerprint = TagFingerprint.of(tag.id)
                handler.post {
                    if (pending === result && foreground) {
                        if (fingerprint == null) finish(null, "empty")
                        else finish(fingerprint)
                    }
                }
            }, flags, null)
            handler.postDelayed({ if (pending === result) finish(null, "timeout") }, 45_000)
        } catch (_: Exception) {
            finish(null, "failed")
        }
    }

    private fun finish(value: String?, error: String? = null) {
        val result = pending ?: return
        pending = null
        owner = null
        handler.removeCallbacksAndMessages(null)
        runCatching { reader?.disableReaderMode(activity) }
        reader = null
        if (error == null) result.success(value) else result.error(error, null, null)
    }
}
