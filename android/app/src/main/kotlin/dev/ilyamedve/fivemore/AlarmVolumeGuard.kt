package dev.ilyamedve.fivemore

import android.app.NotificationManager
import android.content.Context
import android.media.AudioManager
import android.os.Build

internal data class RaisedAlarmVolume(val original: Int, val applied: Int)

internal interface AlarmStream {
    val adjustable: Boolean
    val minimum: Int
    val maximum: Int
    var index: Int
    var pendingRestore: RaisedAlarmVolume?
}

/** Owns only a temporary increase of STREAM_ALARM. All callers run on the main thread. */
internal class AlarmVolumeGuard(private val stream: AlarmStream) {
    constructor(context: Context) : this(AndroidAlarmStream(context))

    fun enforce() {
        try {
            if (!stream.adjustable) return
            val maximum = stream.maximum
            if (maximum <= 0) return
            val floor = maxOf(stream.minimum, (maximum + 1) / 2).coerceAtMost(maximum)
            val current = stream.index
            val saved = stream.pendingRestore
            if (current >= floor) {
                if (saved != null && current != saved.applied) stream.pendingRestore = null
                return
            }
            val original = if (saved != null && (saved.applied == floor || current == saved.applied)) saved.original else current
            // Confirm the rollback value before each increase, even after a failed preferences write.
            stream.pendingRestore = RaisedAlarmVolume(original, floor)
            try {
                stream.index = floor
            } catch (_: SecurityException) {
                // A denied increase does not give us ownership of a future user adjustment.
                stream.pendingRestore = null
            }
        } catch (_: RuntimeException) {
            // Device policy or unavailable storage must not interrupt alarm playback.
        }
    }

    fun restore() {
        try {
            val saved = stream.pendingRestore ?: return
            if (!stream.adjustable) return
            if (stream.index == saved.applied) {
                stream.index = saved.original
                if (stream.index == saved.applied) return
            }
            // A different current level belongs to the user. Leave it in place.
            stream.pendingRestore = null
        } catch (_: RuntimeException) {
            // Retain the saved pair for the next native recovery pass.
        }
    }
}

private class AndroidAlarmStream(private val context: Context) : AlarmStream {
    private val audio by lazy { context.getSystemService(AudioManager::class.java) }
    private val notifications by lazy { context.getSystemService(NotificationManager::class.java) }
    private val prefs by lazy {
        context.createDeviceProtectedStorageContext().getSharedPreferences("five_more_alarm_volume", Context.MODE_PRIVATE)
    }
    override val adjustable: Boolean get() = !audio.isVolumeFixed &&
        notifications.currentInterruptionFilter != NotificationManager.INTERRUPTION_FILTER_NONE
    override val minimum: Int get() = if (Build.VERSION.SDK_INT >= 28) audio.getStreamMinVolume(AudioManager.STREAM_ALARM) else 0
    override val maximum: Int get() = audio.getStreamMaxVolume(AudioManager.STREAM_ALARM)
    override var index: Int
        get() = audio.getStreamVolume(AudioManager.STREAM_ALARM)
        set(value) { audio.setStreamVolume(AudioManager.STREAM_ALARM, value, 0) }
    override var pendingRestore: RaisedAlarmVolume?
        get() = if (prefs.contains("original")) RaisedAlarmVolume(prefs.getInt("original", 0), prefs.getInt("applied", -1)) else null
        set(value) {
            val edit = prefs.edit()
            if (value == null) edit.remove("original").remove("applied")
            else edit.putInt("original", value.original).putInt("applied", value.applied)
            check(edit.commit()) { "Could not persist alarm volume" }
        }
}
