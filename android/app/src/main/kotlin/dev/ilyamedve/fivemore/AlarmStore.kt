package dev.ilyamedve.fivemore

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import dev.ilyamedve.fivemore.AlarmSafety.Snapshot

/** Durable state is written synchronously before an alarm or notification action is acknowledged. */
class AlarmStore(context: Context) {
    private val storage = context.createDeviceProtectedStorageContext()
    private val prefs = storage.getSharedPreferences("five_more_alarms", Context.MODE_PRIVATE)

    // All mutations run on this process's main thread. A failed preference
    // commit can change in-memory values. Keep the last accepted snapshot
    // until the next successful disk write, including a verified live ring.
    companion object {
        private val recovery = AlarmSafety.WriteRecovery()
        var revision = 0L
            private set
        val hasPendingWrite: Boolean get() = recovery.pending != null
    }

    private fun snapshot() = recovery.pending ?: Snapshot(prefs.getString("alarms", null), prefs.getString("events", null))

    private fun write(alarms: List<JSONObject>? = null, events: JSONArray? = null, liveRing: Boolean = false) {
        val previous = snapshot()
        val next = Snapshot(alarms?.let { JSONArray(it).toString() } ?: previous.alarms,
            events?.toString() ?: previous.events)
        revision++
        recovery.persist(previous, next, liveRing) { retry ->
            val editor = prefs.edit().putString("alarms", next.alarms).putString("events", next.events)
            // Force a physical retry when Android cached the bytes on failure.
            if (retry) editor.putString("retry", UUID.randomUUID().toString())
            editor.commit()
        }
    }

    fun retryPending() {
        if (hasPendingWrite) write()
    }

    fun alarms(): List<JSONObject> = jsonArray(snapshot().alarms)
        .let { array ->
            (0 until array.length()).map { index ->
                array.getJSONObject(index).also { alarm ->
                    // Reading a pre-v0.3 occurrence must not silently opt it into harder challenges.
                    // Its next ordinary native write persists this additive default.
                    if (!alarm.has("escalateOnSnooze")) alarm.put("escalateOnSnooze", false)
                    if (!alarm.has("moveSnoozeButton")) alarm.put("moveSnoozeButton", false)
                }
            }
        }

    fun get(id: String): JSONObject? = alarms().firstOrNull { it.optString("id") == id }

    var recoveryError: String?
        get() = prefs.getString("recoveryError", null)
        set(value) {
            retryPending()
            check(prefs.edit().putString("recoveryError", value).commit()) { "Cannot persist alarm recovery result" }
        }

    fun put(alarm: JSONObject) {
        val all = alarms().filterNot { it.optString("id") == alarm.getString("id") } + alarm
        write(alarms = all)
    }

    fun remove(id: String) {
        write(alarms = alarms().filterNot { it.optString("id") == id })
    }

    private fun eventRecord(alarm: JSONObject, type: String, at: Long): JSONObject = JSONObject()
            .put("eventId", UUID.randomUUID().toString())
            .put("id", alarm.getString("id"))
            .put("occurrenceId", alarm.optString("occurrenceId"))
            .put("configurationId", alarm.optString("configurationId"))
            .put("type", type)
            .put("exitKind", AlarmRules.exitKind(type, alarm.optString("dismissalMode")))
            .put("at", at)
            .put("snoozesUsed", alarm.optInt("snoozesUsed"))
            .put("snoozedMinutes", alarm.optInt("snoozedMinutes"))
            .put("snoozeMinutes", alarm.optInt("snoozeMinutes", 5))
            .put("nextAt", alarm.optLong("nextAt"))
            .put("enabled", alarm.optBoolean("enabled"))

    fun event(alarm: JSONObject, type: String, at: Long = System.currentTimeMillis()) {
        val all = jsonArray(snapshot().events)
        all.put(eventRecord(alarm, type, at))
        write(events = all)
    }

    /** A terminal event always identifies the occurrence that just ended. */
    fun finish(previous: JSONObject, next: JSONObject, type: String) {
        val events = jsonArray(snapshot().events)
        events.put(eventRecord(previous, type, System.currentTimeMillis()))
        val id = previous.getString("id")
        val others = alarms().filterNot { it.optString("id") == id }
        write(if (AlarmRules.isPreviewId(id)) others else others + next, events)
    }

    fun snooze(alarm: JSONObject) {
        val all = alarms().filterNot { it.optString("id") == alarm.getString("id") } + alarm
        write(all, jsonArray(snapshot().events).put(eventRecord(alarm, "snoozed", System.currentTimeMillis())))
    }

    fun fire(alarm: JSONObject, at: Long, firstDelivery: Boolean) {
        val all = alarms().filterNot { it.optString("id") == alarm.getString("id") } + alarm
        if (!firstDelivery) {
            write(all, liveRing = true)
            return
        }
        val events = runCatching { jsonArray(snapshot().events).put(eventRecord(alarm, "fired", at)) }.getOrNull()
        // A malformed journal must not prevent this verified alarm from
        // reaching playback. Keep its original bytes for recovery.
        write(all, events, liveRing = true)
        check(events != null) { "Cannot append alarm event" }
    }

    fun drainEvents(): List<Map<String, Any?>> {
        val all = jsonArray(snapshot().events)
        return (0 until all.length()).map { all.getJSONObject(it).toMap() }
    }

    /** Acknowledge only after Flutter has durably persisted its copy of these events. */
    fun ackEvents(ids: Set<String>) {
        val all = jsonArray(snapshot().events)
        val remaining = JSONArray()
        var configs = alarms()
        for (i in 0 until all.length()) {
            val event = all.getJSONObject(i)
            if (event.optString("eventId") !in ids) remaining.put(event)
            else if (event.optString("type") in setOf("dismissed", "emergency_dismissed")) {
                configs = configs.filterNot { alarm ->
                    !AlarmRules.isPreviewId(alarm.optString("id")) &&
                    alarm.optString("id") == event.optString("id") &&
                    alarm.optString("configurationId").isNotEmpty() &&
                    alarm.optString("configurationId") == event.optString("configurationId") &&
                    alarm.optString("occurrenceId") == event.optString("occurrenceId") &&
                    alarm.optString("state") == "disabled" && alarm.optBoolean("deleteAfterDismiss") &&
                    (alarm.optJSONArray("weekdays")?.length() ?: 0) == 0
                }
            }
        }
        write(configs, remaining)
    }

    private fun jsonArray(raw: String?): JSONArray = if (raw == null) JSONArray() else JSONArray(raw)
}

fun JSONObject.toMap(): Map<String, Any?> = keys().asSequence().associateWith { key ->
    when (val value = get(key)) {
        JSONObject.NULL -> null
        is JSONObject -> value.toMap()
        is JSONArray -> (0 until value.length()).map { value.get(it) }
        else -> value
    }
}
