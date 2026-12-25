package dev.ilyamedve.fivemore

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.AudioManager
import android.os.SystemClock
import android.media.RingtoneManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import org.json.JSONObject

/** Owns sound and buttons independently of the Flutter engine and activity lifecycle. */
class AlarmRingingService : Service() {
    private val handler = Handler(Looper.getMainLooper())
    private var player: MediaPlayer? = null
    private var preparing: MediaPlayer? = null
    private var mixSnapshot: JSONObject? = null
    private var mixRevision = -1L
    private var currentBoot = -1
    private val preparationTimeout = Runnable { preparing?.let(::failedSource) }
    private var sources = emptyList<Uri>()
    private var nextSource = 0
    private var wakeLock: PowerManager.WakeLock? = null
    private var currentOccurrence: String? = null
    private var currentId: String? = null
    private var currentGeneration = -1
    private var vibrating = false
    private var soundStarted = 0L
    private var previousQuiet = false
    private var previousCall = false
    private var returnStarted: Long? = null
    private var returnFrom = 0f
    private var lastLevel = 0f
    private val volumeGuard by lazy { AlarmVolumeGuard(this) }
    private var nextVolumeCheck = 0L
    private val attributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM)
        .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION).build()
    private fun callActive(): Boolean = getSystemService(AudioManager::class.java).mode in setOf(
        AudioManager.MODE_RINGTONE, AudioManager.MODE_IN_CALL, AudioManager.MODE_IN_COMMUNICATION, AudioManager.MODE_CALL_SCREENING)

    // One mixer owns the final level. Audio focus loss alone never suppresses an alarm.
    private val mixAudio = object : Runnable {
        override fun run() {
            val id = currentId ?: return
            // Re-read only after a state change such as Quiet. A failed
            // read cannot prove that the current player should be stopped.
            if (mixRevision != AlarmStore.revision) {
                val latest = runCatching { AlarmStore(this@AlarmRingingService).get(id) }.getOrNull()
                if (latest != null) {
                    if (latest.optString("state") != "ringing" || latest.optString("occurrenceId") != currentOccurrence ||
                        latest.optInt("snoozesUsed") != currentGeneration) return
                    mixSnapshot = latest
                    mixRevision = AlarmStore.revision
                }
            }
            val alarm = mixSnapshot ?: return
            val now = SystemClock.elapsedRealtime()
            val call = callActive()
            val remaining = AlarmAudioRules.remaining(now, alarm.optLong("quietDeadline"), alarm.optInt("quietBoot", -1), currentBoot)
            val quiet = remaining > 0L
            if ((previousCall && !call) || (previousQuiet && !quiet)) {
                returnStarted = now
                returnFrom = lastLevel
            }
            val target = AlarmAudioRules.level(now - soundStarted, alarm.optInt("volumeRampSeconds", 10), remaining, null, call)
            val returnProgress = returnStarted?.let { ((now - it) / AlarmAudioRules.RETURN_MS.toFloat()).coerceIn(0f, 1f) } ?: 1f
            val level = if (call) 0f else minOf(target, returnFrom + (target - returnFrom) * returnProgress)
            if (lastLevel != level) runCatching { player?.setVolume(level, level) }
            if (!AlarmRules.isPreviewId(id) && (now >= nextVolumeCheck || call != previousCall)) {
                nextVolumeCheck = now + 1_000L
                if (call || player == null) volumeGuard.restore() else volumeGuard.enforce()
            }
            val shouldVibrate = !call && alarm.optBoolean("vibration", true) && now - soundStarted >= 5_000L
            if (shouldVibrate != vibrating) runCatching {
                if (shouldVibrate) vibration.vibrate(VibrationEffect.createWaveform(longArrayOf(0, 500, 650, 500, 1500), 0), attributes)
                else vibration.cancel()
                vibrating = shouldVibrate
            }
            lastLevel = level
            previousCall = call
            previousQuiet = quiet
            val adjusting = returnProgress < 1f || now - soundStarted < alarm.optInt("volumeRampSeconds", 10) * 1000L
            handler.postDelayed(this, if (adjusting) 100L else 250L)
        }
    }
    private val renewWakeLock = object : Runnable {
        override fun run() {
            if (currentOccurrence == null) return
            // Bounded acquisitions renew while this foreground alarm owns playback.
            // Process death releases the lock; onDestroy removes this callback.
            wakeLock?.acquire(10 * 60_000L)
            handler.postDelayed(this, 5 * 60_000L)
        }
    }
    private val vibration: Vibrator by lazy {
        if (Build.VERSION.SDK_INT >= 31) getSystemService(VibratorManager::class.java).defaultVibrator
        else @Suppress("DEPRECATION") (getSystemService(VIBRATOR_SERVICE) as Vibrator)
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        val channel = NotificationChannel(CHANNEL_ID, appText(R.string.alarm), NotificationManager.IMPORTANCE_HIGH).apply {
            description = appText(R.string.ringing_alarms_and_wake_up_controls)
            lockscreenVisibility = Notification.VISIBILITY_PRIVATE
            // Sound is controlled by the service; channel defaults must not play it twice.
            setSound(null, null)
            enableVibration(false)
        }
        getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        wakeLock = getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "five_more:ringing").apply {
            setReferenceCounted(false)
        }
    }

    override fun onConfigurationChanged(newConfig: android.content.res.Configuration) {
        super.onConfigurationChanged(newConfig)
        // Refresh visible controls without touching the occurrence or audio player.
        runCatching {
            currentId?.let { id ->
                AlarmStore(this).get(id)?.takeIf { it.optString("state") == "ringing" }?.let {
                    getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, notification(it))
                }
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val engine = AlarmEngine(this)
        val alarm = runCatching { engine.ringing() }.getOrElse {
            // A transient read error does not mean an existing ring ended.
            if (currentOccurrence != null) return START_STICKY
            stopSelf()
            return START_NOT_STICKY
        }
        if (alarm == null) {
            stopSelf()
            return START_NOT_STICKY
        }
        try {
            val notification = notification(alarm)
            if (Build.VERSION.SDK_INT >= 29) startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK)
            else startForeground(NOTIFICATION_ID, notification)
        } catch (_: Exception) {
            engine.retryPlayback()
            if (currentOccurrence != null) return START_STICKY
            stopSelf()
            return START_NOT_STICKY
        }
        ArchiveWriter.interruptForAlarm()
        ExtrasBridge.interruptForAlarm()
        // A preview preempted by a real alarm may have expired while waiting.
        if (AlarmRules.isPreviewId(alarm.getString("id")) &&
            System.currentTimeMillis() - alarm.optLong("ringingSince") >= AlarmRules.PREVIEW_RING_LIMIT_MS) {
            expirePreview(alarm)
            return START_NOT_STICKY
        }
        if (currentOccurrence != alarm.optString("occurrenceId") || currentGeneration != alarm.optInt("snoozesUsed")) {
            currentOccurrence = alarm.optString("occurrenceId")
            currentId = alarm.getString("id")
            playbackAlarmId = currentId
            currentGeneration = alarm.optInt("snoozesUsed")
            handler.removeCallbacksAndMessages(null)
            stopSound()
            wakeLock?.let { if (it.isHeld) it.release() }
            renewWakeLock.run()
            startSound(alarm)
            AlarmRules.automaticStopDelay(alarm.getString("id"), alarm.optLong("ringingSince"), System.currentTimeMillis())?.let { remaining ->
                handler.postDelayed({ expirePreview(alarm) }, remaining)
            }
        }
        return START_STICKY
    }

    // A delayed callback belongs to the original preview, never the new head.
    private fun expirePreview(alarm: JSONObject) {
        AlarmEngine(this).dismiss(
            alarm.getString("id"), timedOut = true,
            occurrenceId = alarm.getString("occurrenceId"), generation = alarm.optInt("snoozesUsed"),
        )
    }

    private fun notification(alarm: JSONObject): Notification {
        val id = alarm.getString("id")
        val occurrence = alarm.getString("occurrenceId")
        val generation = alarm.optInt("snoozesUsed")
        val actionKey = "${Uri.encode(id)}/${Uri.encode(occurrence)}/$generation"
        val open = PendingIntent.getActivity(this, 0,
            Intent(this, MainActivity::class.java)
                .setData(Uri.parse("fivemore://ring/${Uri.encode(id)}"))
                .putExtra("alarmId", id)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        val neutral = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_alarm_notification)
            .setContentTitle(if (AlarmRules.isPreviewId(id)) appText(R.string.test_alarm)
                else appText(R.string.alarm_for_time, alarmClockLabel(alarm.optInt("hour"), alarm.optInt("minute"))))
            .setContentText(appText(R.string.alarm_ringing))
            .setContentIntent(open)
            .setCategory(Notification.CATEGORY_ALARM)
            .setOngoing(true)
        val builder = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_alarm_notification)
            .setContentTitle(if (AlarmRules.isPreviewId(id)) appText(R.string.test_alarm) else alarm.optString("title").ifBlank { appText(R.string.alarm_for_time, alarmClockLabel(alarm.optInt("hour"), alarm.optInt("minute"))) })
            .setContentText(if (alarm.optString("dismissalMode", "challenge") == "normal") appText(R.string.alarm_ringing) else appText(R.string.open_the_challenge_to_dismiss_the_alarm))
            .setCategory(Notification.CATEGORY_ALARM)
            .setVisibility(Notification.VISIBILITY_PRIVATE)
            .setOngoing(true)
            .setOnlyAlertOnce(currentOccurrence == occurrence && currentGeneration == generation)
            .setAutoCancel(false)
            .setContentIntent(open)
            .setFullScreenIntent(open, true)
        // Keep the same fenced actions before unlock without exposing the title.
        fun addAction(action: Notification.Action) {
            neutral.addAction(action)
            builder.addAction(action)
        }
        if (alarm.optString("dismissalMode", "challenge") == "normal") {
            val stop = PendingIntent.getBroadcast(this, 0,
                Intent(this, AlarmReceiver::class.java).setAction(AlarmEngine.ACTION_DISMISS)
                    .setData(Uri.parse("fivemore://dismiss/$actionKey"))
                    .putExtra("alarmId", id).putExtra("occurrenceId", occurrence).putExtra("generation", generation),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            addAction(Notification.Action.Builder(null, appText(R.string.dismiss), stop).build())
        } else addAction(Notification.Action.Builder(null, appText(R.string.wake_up), open).build())
        if (!alarm.optBoolean("moveSnoozeButton") && alarm.optInt("snoozedMinutes", alarm.optInt("snoozesUsed") * alarm.optInt("snoozeMinutes", 5)) < alarm.optInt("snoozeBudgetMinutes", alarm.optInt("maxSnoozes", 3) * alarm.optInt("snoozeMinutes", 5))) {
            val snooze = PendingIntent.getBroadcast(this, 0,
                Intent(this, AlarmReceiver::class.java).setAction(AlarmEngine.ACTION_SNOOZE)
                    .setData(Uri.parse("fivemore://snooze/$actionKey"))
                    .putExtra("alarmId", id).putExtra("occurrenceId", occurrence).putExtra("generation", generation),
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
            val remaining = alarm.optInt("snoozeBudgetMinutes", alarm.optInt("maxSnoozes", 3) * alarm.optInt("snoozeMinutes", 5)) - alarm.optInt("snoozedMinutes", alarm.optInt("snoozesUsed") * alarm.optInt("snoozeMinutes", 5))
            addAction(Notification.Action.Builder(null, appText(R.string.snooze_minutes, minOf(alarm.optInt("snoozeMinutes", 5), remaining)), snooze).build())
        }
        return builder.setPublicVersion(neutral.build()).build()
    }

    private fun startSound(alarm: JSONObject) {
        nextVolumeCheck = 0L
        if (AlarmRules.isPreviewId(alarm.getString("id"))) volumeGuard.restore()
        val now = SystemClock.elapsedRealtime()
        // Service/Flutter restarts never restart the ramp. Across a boot, return
        // full sound conservatively; wall-clock changes cannot extend it.
        currentBoot = AlarmEngine(this).bootCount()
        mixSnapshot = alarm
        mixRevision = AlarmStore.revision
        soundStarted = if (currentBoot >= 0 && alarm.optInt("ringBoot", -1) == currentBoot)
            alarm.optLong("ringStartedElapsed", now - 60_000L) else now - 60_000L
        previousCall = callActive()
        previousQuiet = AlarmEngine(this).quietRemaining(alarm) > 0L
        returnStarted = null
        lastLevel = 0f
        // Device ringtone can be inaccessible before unlock, so a bundled sound is mandatory.
        val selected = try { ExtrasBridge.soundUri(this, alarm.optString("sound", "system")) } catch (_: Exception) { null }
        sources = listOfNotNull(
            selected,
            RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM),
            Uri.parse("android.resource://$packageName/${R.raw.alarm_tone}"),
        ).distinct()
        nextSource = 0
        mixAudio.run()
        prepareSource()
    }

    // Only the active instance may advance the fallback chain. A callback
    // from a superseded preview must not interfere with a real wake-up.
    private fun failedSource(candidate: MediaPlayer) {
        if (candidate !== preparing && candidate !== player) return
        handler.removeCallbacks(preparationTimeout)
        preparing = null
        player = null
        candidate.release()
        prepareSource()
    }

    private fun prepareSource() {
        val uri = sources.getOrNull(nextSource++)
        if (uri == null) {
            AlarmEngine.reportAudioFailure()
            handler.postDelayed({
                nextSource = 0
                prepareSource()
            }, 5_000L)
            return
        }
        val candidate = runCatching { MediaPlayer() }.getOrNull()
        if (candidate == null) {
            prepareSource()
            return
        }
        preparing = candidate
        try {
            candidate.setAudioAttributes(attributes)
            candidate.setDataSource(this, uri)
            candidate.isLooping = true
            candidate.setOnErrorListener { failed, _, _ ->
                failedSource(failed)
                true
            }
            candidate.setOnCompletionListener { ended -> failedSource(ended) }
            candidate.setOnPreparedListener { ready ->
                if (ready !== preparing) return@setOnPreparedListener
                handler.removeCallbacks(preparationTimeout)
                try {
                    if (!AlarmRules.isPreviewId(currentId.orEmpty()) && !callActive()) volumeGuard.enforce()
                    ready.setVolume(lastLevel, lastLevel)
                    ready.start()
                    AlarmEngine.reportPlayerStarted()
                    player = ready
                    preparing = null
                    nextVolumeCheck = 0L
                } catch (_: Exception) {
                    failedSource(ready)
                }
            }
            handler.postDelayed(preparationTimeout, 2_500L)
            candidate.prepareAsync()
        } catch (_: Exception) {
            failedSource(candidate)
        }
    }

    private fun stopSound() {
        mixSnapshot = null
        preparing?.release()
        preparing = null
        player?.let {
            try { it.stop() } catch (_: IllegalStateException) { }
            it.release()
        }
        player = null
        runCatching { vibration.cancel() }
        vibrating = false
    }

    override fun onDestroy() {
        currentOccurrence = null
        currentId = null
        playbackAlarmId = null
        handler.removeCallbacksAndMessages(null)
        stopSound()
        volumeGuard.restore()
        wakeLock?.let { if (it.isHeld) it.release() }
        stopForeground(STOP_FOREGROUND_REMOVE)
        super.onDestroy()
    }

    companion object {
        var playbackAlarmId: String? = null
            private set
        const val CHANNEL_ID = "five_more_alarm_v1"
        const val NOTIFICATION_ID = 504
    }
}
