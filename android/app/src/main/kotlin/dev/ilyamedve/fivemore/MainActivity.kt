package dev.ilyamedve.fivemore

import android.Manifest
import android.app.NotificationManager
import android.app.admin.DevicePolicyManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.view.WindowManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var extras: ExtrasBridge? = null
    private var nfc: NfcTagReader? = null
    private var archive: ArchiveWriter? = null

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        extras?.permissionResult(requestCode, grantResults)
    }
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        archive?.result(requestCode, resultCode, data)
        extras?.fileResult(requestCode, resultCode, data)
    }
    override fun onPause() {
        nfc?.pause()
        super.onPause()
    }
    override fun onDestroy() {
        nfc?.pause()
        archive?.close()
        extras?.dispose()
        super.onDestroy()
    }
    override fun onCreate(savedInstanceState: Bundle?) {
        if (runCatching { AlarmEngine(this).ringing() != null }.getOrDefault(false)) enableWakeScreen()
        super.onCreate(savedInstanceState)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.getBooleanExtra("bedtime", false)) extras?.bedtimeOpened()
        if (runCatching { AlarmEngine(this).ringing() != null }.getOrDefault(false)) enableWakeScreen()
    }

    private fun enableWakeScreen() {
        updateWakeScreen(true)
    }

    private fun updateWakeScreen(ringing: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(ringing)
            setTurnScreenOn(ringing)
        } else {
            @Suppress("DEPRECATION")
            if (ringing) window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
            else window.clearFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
        if (ringing) window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        else window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger
        nfc = NfcTagReader(this, MethodChannel(messenger, "five_more/nfc"))
        archive = ArchiveWriter(this, MethodChannel(messenger, "five_more/export"))
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "five_more/language").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "get" -> result.success(AppLanguage.get(this))
                    "set" -> {
                        AppLanguage.set(this, call.arguments as String)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("language_settings", error.message, null)
            }
        }
        extras = ExtrasBridge(this, MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "five_more/extras"))
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "five_more/alarm").setMethodCallHandler { call, result ->
            try {
                val engine = AlarmEngine(this)
                val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                val id = args["id"] as? String ?: ""
                when (call.method) {
                    "schedule" -> result.success(engine.schedule(args))
                    "cancel" -> result.success(engine.cancel(id, remove = args["remove"] == true))
                    "snooze" -> result.success(engine.snooze(id, args["occurrenceId"] as? String ?: "",
                        (args["generation"] as? Number)?.toInt() ?: -1, (args["minutes"] as? Number)?.toInt()))
                    "quiet" -> result.success(engine.quiet(id, args["occurrenceId"] as? String ?: "", (args["generation"] as? Number)?.toInt() ?: -1))
                    "dismiss" -> result.success(engine.dismiss(id, emergency = args["emergency"] == true, occurrenceId = args["occurrenceId"] as? String, generation = (args["generation"] as? Number)?.toInt()))
                    "getSnoozedAlarms" -> result.success(engine.getSnoozedAlarms())
                    "status" -> result.success(engine.status())
                    "restoreAlarms" -> result.success(engine.restoreAlarms())
                    "getRingingAlarm" -> {
                        val ringing = engine.getRingingAlarm()
                        updateWakeScreen(ringing != null)
                        result.success(ringing)
                    }
                    "drainEvents" -> result.success(AlarmStore(this).drainEvents())
                    "ackEvents" -> {
                        val ids = (args["eventIds"] as? List<*>)?.filterIsInstance<String>()?.toSet() ?: emptySet()
                        AlarmStore(this).ackEvents(ids)
                        result.success(mapOf("ok" to true))
                    }
                    "testAlarm" -> result.success(engine.testAlarm(id, args["delaySeconds"]))
                    "cancelTestAlarm" -> result.success(engine.cancelTestAlarm(id))
                    "requestPermissions" -> {
                        val opened = requestPermission(args["target"] as? String)
                        result.success(if (opened) engine.status() else engine.status() + mapOf(
                            "ok" to false, "error" to "settings_unavailable",
                        ))
                    }
                    else -> result.notImplemented()
                }
            } catch (error: Exception) {
                result.error("native_alarm_error", error.message ?: "Alarm operation failed", null)
            }
        }
    }

    /** An explicit checklist row opens only its own system setting, never another permission. */
    private fun requestPermission(target: String?): Boolean {
        val notifications = getSystemService(NotificationManager::class.java)
        return when (target) {
            null -> { requestNextPermission(); true }
            "notifications" -> {
                if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
                    val preferences = getSharedPreferences("five_more_permissions", MODE_PRIVATE)
                    if (!preferences.getBoolean("notification_requested", false) || shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)) {
                        preferences.edit().putBoolean("notification_requested", true).apply()
                        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 501)
                        return true
                    }
                }
                val channel = notifications.getNotificationChannel(AlarmRingingService.CHANNEL_ID)
                if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) openChannelSettings()
                else openSettings(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
            }
            "exactAlarms" -> {
                if (Build.VERSION.SDK_INT >= 31) openSettings(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, Uri.parse("package:$packageName")))
                else openSettings(appDetailsIntent())
            }
            "fullScreenIntent" -> {
                val channel = notifications.getNotificationChannel(AlarmRingingService.CHANNEL_ID)
                if (channel != null && channel.importance < NotificationManager.IMPORTANCE_HIGH) openChannelSettings()
                else if (Build.VERSION.SDK_INT >= 34) openSettings(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, Uri.parse("package:$packageName")))
                else openChannelSettings()
            }
            "battery" -> {
                val power = getSystemService(PowerManager::class.java)
                if (power.isIgnoringBatteryOptimizations(packageName)) {
                    openSettings(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
                } else {
                    openSettings(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName")))
                }
            }
            "deviceAdmin" -> when (AlarmDeviceAdminReceiver.active(this)) {
                null -> false
                true -> openSettings(Intent(Settings.ACTION_SECURITY_SETTINGS))
                false -> openSettings(
                    Intent(DevicePolicyManager.ACTION_ADD_DEVICE_ADMIN)
                        .putExtra(DevicePolicyManager.EXTRA_DEVICE_ADMIN, AlarmDeviceAdminReceiver.component(this))
                        .putExtra(DevicePolicyManager.EXTRA_ADD_EXPLANATION, appText(R.string.alarm_admin_explanation))
                )
            }
            "powerMenuGuard" -> {
                PowerMenuProtection.setRequested(this, true)
                try {
                    // Optional OEM panel; the public accessibility overview is the fallback.
                    startActivity(Intent("android.settings.ACCESSIBILITY_DETAILS_SETTINGS")
                        .putExtra(Intent.EXTRA_COMPONENT_NAME, PowerMenuProtection.component(this)))
                    true
                } catch (_: Exception) {
                    openSettings(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS))
                }
            }
            "removePowerMenuGuard" -> {
                PowerMenuProtection.setRequested(this, false)
                true
            }
            "removeDeviceAdmin" -> {
                if (AlarmDeviceAdminReceiver.active(this) == null) false
                else {
                    // Android revocation is asynchronous. Flutter rechecks actual state;
                    // this branch never claims that removal already finished.
                    getSystemService(DevicePolicyManager::class.java)
                        .removeActiveAdmin(AlarmDeviceAdminReceiver.component(this))
                    true
                }
            }
            "appSettings" -> openSettings(appDetailsIntent())
            "alarmVolume" -> openSettings(Intent(Settings.ACTION_SOUND_SETTINGS))
            else -> false
        }
    }

    private fun openChannelSettings(): Boolean = openSettings(
        Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            .putExtra(Settings.EXTRA_CHANNEL_ID, AlarmRingingService.CHANNEL_ID)
    )

    private fun appDetailsIntent() = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:$packageName"))

    private fun openSettings(intent: Intent): Boolean {
        try {
            startActivity(intent)
            return true
        } catch (_: ActivityNotFoundException) {
            // OEM settings apps may not provide a standard panel. The app page is a safe fallback.
        } catch (_: SecurityException) { }
        return try {
            startActivity(appDetailsIntent())
            true
        } catch (_: Exception) { false }
    }

    override fun onResume() {
        super.onResume()
        nfc?.resume()
        val engine = AlarmEngine(this)
        engine.reschedule(skipRinging = true, resume = true)
        val ringing = runCatching { engine.ringing() != null }.getOrElse { return }
        updateWakeScreen(ringing)
        if (ringing) {
            engine.startPlayback()
        } else {
            // Recovery may just have resolved an expired stored occurrence.
            stopService(Intent(this, AlarmRingingService::class.java))
        }
    }

    /** One explicit system step at a time; Flutter rechecks status when it resumes. */
    private fun requestNextPermission() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            val preferences = getSharedPreferences("five_more_permissions", MODE_PRIVATE)
            if (preferences.getBoolean("notification_requested", false) && !shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)) {
                startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
                return
            }
            preferences.edit().putBoolean("notification_requested", true).apply()
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 501)
            return
        }
        if (Build.VERSION.SDK_INT >= 31 && !AlarmEngine(this).canSchedule()) {
            startActivity(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, Uri.parse("package:$packageName")))
            return
        }
        val notifications = getSystemService(NotificationManager::class.java)
        if (!AlarmEngine(this).notificationsEnabled()) {
            startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
            return
        }
        val channel = notifications.getNotificationChannel(AlarmRingingService.CHANNEL_ID)
        if (channel != null && channel.importance < NotificationManager.IMPORTANCE_HIGH) {
            startActivity(Intent(Settings.ACTION_CHANNEL_NOTIFICATION_SETTINGS)
                .putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
                .putExtra(Settings.EXTRA_CHANNEL_ID, AlarmRingingService.CHANNEL_ID))
            return
        }
        if (Build.VERSION.SDK_INT >= 34 && !notifications.canUseFullScreenIntent()) {
            startActivity(Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, Uri.parse("package:$packageName")))
        }
    }
}
