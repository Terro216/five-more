import Flutter
import Foundation
import CoreFoundation
import UIKit
import ImageIO

#if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
import AlarmKit
import AppIntents
import SwiftUI
#endif

/// The platform channel is present even on a toolchain without AlarmKit.
@MainActor
final class FiveMoreAlarmBridge: NSObject {
  private let channel: FlutterMethodChannel
  private var implementation: AnyObject?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "five_more/alarm", binaryMessenger: messenger)
    super.init()
    #if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
    if #available(iOS 26.0, *) {
      let engine = FiveMoreAlarmEngine()
      implementation = engine
      channel.setMethodCallHandler { call, result in
        Task { @MainActor in await engine.handle(call, result: result) }
      }
      return
    }
    #endif
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "status":
        result([
          "platform": "ios", "supported": false, "exactAlarms": false,
          "notifications": false, "fullScreenIntent": false,
          "challengeEnforced": false, "scheduledCount": 0, "alarms": [],
          "error": NSLocalizedString("Alarms require iOS 26 or later and a build with AlarmKit.", comment: ""),
        ])
      case "getRingingAlarm": result(nil)
      case "drainEvents": result([])
      case "ackEvents": result(["ok": true])
      default:
        result(["ok": false, "error": NSLocalizedString("Only practice is available on this device.", comment: "")])
      }
    }
  }
}

#if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
@available(iOS 26.0, *)
private struct FiveMoreAlarmMetadata: AlarmMetadata {
  var logicalID: String
}

/// All store operations and App Intents execute on the main actor. Intents run
/// in the app process; no extension/App Group or background Dart isolate is used.
@MainActor
private enum FiveMoreAlarmStore {
  static let key = "fiveMore.nativeAlarms.v1"
  static var data: [String: Any] {
    get { UserDefaults.standard.dictionary(forKey: key) ?? [:] }
    set { UserDefaults.standard.set(newValue, forKey: key) }
  }

  static var configurations: [String: [String: Any]] {
    get {
      let saved = data["configurations"] as? [String: [String: Any]] ?? [:]
      return saved.mapValues { original in
        var config = original
        // Legacy occurrences keep their original difficulty until the user opts in.
        // The next configuration write persists this additive default.
        if config["escalateOnSnooze"] == nil { config["escalateOnSnooze"] = false }
        if config["moveSnoozeButton"] == nil { config["moveSnoozeButton"] = false }
        return config
      }
    }
    set { var root = data; root["configurations"] = newValue; data = root }
  }

  static var instances: [String: [String: Any]] {
    get { data["instances"] as? [String: [String: Any]] ?? [:] }
    set { var root = data; root["instances"] = newValue; data = root }
  }

  static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

  static func appendEvent(_ record: [String: Any], type: String, nextAt: Int64? = nil) {
    var root = data
    var events = root["events"] as? [[String: Any]] ?? []
    var event: [String: Any] = [
      "eventId": UUID().uuidString, "id": record["id"] as? String ?? "",
      "occurrenceId": record["occurrenceId"] as? String ?? "",
      "configurationId": record["configurationId"] as? String ?? "",
      "type": type, "at": now(), "snoozesUsed": record["snoozesUsed"] as? Int ?? 0,
      "snoozedMinutes": record["snoozedMinutes"] as? Int ?? 0,
    ]
    if let nextAt { event["nextAt"] = nextAt }
    events.append(event)
    root["events"] = events
    data = root
  }

  static func drainEvents() -> [[String: Any]] {
    // The historical channel name is retained, but this is a non-destructive
    // peek. Dart acknowledges event IDs only after its own durable write.
    data["events"] as? [[String: Any]] ?? []
  }

  static func acknowledgeEvents(_ ids: [String]) {
    let accepted = Set(ids)
    var root = data
    let events = root["events"] as? [[String: Any]] ?? []
    var configs = root["configurations"] as? [String: [String: Any]] ?? [:]
    for event in events where accepted.contains(event["eventId"] as? String ?? "") {
      let id = event["id"] as? String ?? ""
      let token = event["configurationId"] as? String ?? ""
      guard !id.hasPrefix("preview:"), !token.isEmpty,
        ["dismissed", "emergency_dismissed"].contains(event["type"] as? String ?? ""),
        let config = configs[id], config["configurationId"] as? String == token,
        config["enabled"] as? Bool == false, config["deleteAfterDismiss"] as? Bool == true,
        (config["weekdays"] as? [Int] ?? []).isEmpty else { continue }
      configs.removeValue(forKey: id)
    }
    root["configurations"] = configs
    root["events"] = events.filter { !accepted.contains($0["eventId"] as? String ?? "") }
    data = root
  }

  static func suppressSystemStop(_ systemID: String, until: Int64?) {
    var all = instances
    guard var record = all[systemID] else { return }
    if let until { record["appStopUntil"] = until }
    else { record.removeValue(forKey: "appStopUntil") }
    all[systemID] = record
    instances = all
  }

  /// Remove expired action guards and abandoned transient records without
  /// treating a missing daemon entry as proof of successful delivery. A grace
  /// period allows a delayed Stop intent to record its event first.
  static func pruneTransientState(liveSystemIDs: Set<String>) {
    let timestamp = now()
    var all = instances
    var changed = false
    for (systemID, original) in all {
      var record = original
      for key in ["appStopUntil", "ignoreAlertsUntil"] {
        if let until = record[key] as? NSNumber, until.int64Value <= timestamp {
          record.removeValue(forKey: key)
          changed = true
        }
      }
      let expectedAt = (record["nextAt"] as? NSNumber)?.int64Value ?? timestamp
      let transient = record["kind"] as? String != "base"
      if transient, !liveSystemIDs.contains(systemID),
        expectedAt + 86_400_000 < timestamp {
        all.removeValue(forKey: systemID)
        changed = true
      } else {
        all[systemID] = record
      }
    }
    if changed { instances = all }
    let referencedIDs = Set(all.values.compactMap { $0["id"] as? String })
    var configs = configurations
    let previewsToRemove = configs.keys.filter {
      $0.hasPrefix("preview:") && !referencedIDs.contains($0)
    }
    if !previewsToRemove.isEmpty {
      for id in previewsToRemove { configs.removeValue(forKey: id) }
      configurations = configs
    }
  }

  static func nextDate(_ config: [String: Any], after now: Date = Date()) -> Date? {
    if let stamp = config["oneShotAt"] as? NSNumber, stamp.doubleValue > 0 {
      let date = Date(timeIntervalSince1970: stamp.doubleValue / 1000)
      return date > now ? date : nil
    }
    let calendar = Calendar.current
    let days = config["weekdays"] as? [Int] ?? []
    let candidates: [Int?] = days.isEmpty ? [nil] : days.map { $0 % 7 + 1 }
    return candidates.compactMap { weekday in
      var components = DateComponents()
      components.hour = config["hour"] as? Int ?? 7
      components.minute = config["minute"] as? Int ?? 30
      components.second = 0
      components.weekday = weekday
      return calendar.nextDate(
        after: now, matching: components, matchingPolicy: .nextTime,
        repeatedTimePolicy: .first, direction: .forward
      )
    }.min()
  }

  /// AlarmKit doesn't launch an arbitrary callback when sound begins. A fired
  /// event is written when an alert is observed or one of its intents executes.
  @discardableResult
  static func markFired(systemID: String) -> [String: Any]? {
    var all = instances
    guard var record = all[systemID] else { return nil }
    if let until = record["ignoreAlertsUntil"] as? NSNumber,
      until.int64Value > now() { return nil }
    let isBase = record["kind"] as? String == "base"
    let lastFire = (record["firedAt"] as? NSNumber)?.doubleValue ?? 0
    let sameDay = Calendar.current.isDate(
      Date(timeIntervalSince1970: lastFire / 1000), inSameDayAs: Date()
    )
    if record["state"] as? String == "ringing" && (!isBase || sameDay) {
      return record
    }
    if isBase || record["occurrenceId"] == nil {
      record["occurrenceId"] = UUID().uuidString
      record["snoozesUsed"] = 0
      record["snoozedMinutes"] = 0
      // This is an observation time, not a claimed daemon delivery timestamp.
      record["firedAt"] = now()
    }
    // Keep the first observed alert in front, including across relaunch.
    // A re-fired snooze gets a new place without losing its occurrence ID.
    let tail = all.values.filter { $0["state"] as? String == "ringing" }
      .map { (($0["ringOrder"] ?? $0["firedAt"]) as? NSNumber)?.int64Value ?? 0 }
      .max() ?? 0
    record["ringOrder"] = max(now(), tail + 1)
    record["state"] = "ringing"
    all[systemID] = record
    instances = all
    appendEvent(record, type: "fired")
    return record
  }

  static func finish(systemID: String, type: String) {
    guard var record = instances[systemID] else { return }
    if record["state"] as? String == "dismissed" {
      let timestamp = (record["firedAt"] as? NSNumber)?.doubleValue ?? 0
      let sameDay = Calendar.current.isDateInToday(Date(timeIntervalSince1970: timestamp / 1000))
      if sameDay { return }
    }
    if record["state"] as? String != "ringing" && !(record["kind"] as? String == "snooze" && record["state"] as? String == "scheduled") {
      guard let activeRecord = markFired(systemID: systemID) else { return }
      record = activeRecord
    }
    record["state"] = "dismissed"
    record["ignoreAlertsUntil"] = now() + 15_000
    let id = record["id"] as? String ?? ""
    var configs = configurations
    let repeats = !(configs[id]?["weekdays"] as? [Int] ?? []).isEmpty
    if var config = configs[id] {
      if (config["weekdays"] as? [Int] ?? []).isEmpty {
        config["enabled"] = false
        config.removeValue(forKey: "nextAt")
      } else if let next = nextDate(config) {
        config["nextAt"] = Int64(next.timeIntervalSince1970 * 1000)
      }
      if id.hasPrefix("preview:") {
        configs.removeValue(forKey: id)
      } else {
        configs[id] = config
      }
      // Written with history below.
    }
    var all = instances
    // Retain only the weekly base. Finished one-off, preview and snooze
    // occurrences cannot leave a chain of native instance records behind.
    for (key, candidate) in all where candidate["id"] as? String == id {
      if repeats && candidate["kind"] as? String == "base" {
        if key == systemID { all[key] = record }
      } else {
        all.removeValue(forKey: key)
      }
    }
    var root = data
    var events = root["events"] as? [[String: Any]] ?? []
    events.append([
      "eventId": UUID().uuidString, "id": id,
      "occurrenceId": record["occurrenceId"] as? String ?? "",
      "configurationId": record["configurationId"] as? String ?? "",
      "type": type, "at": now(), "snoozesUsed": record["snoozesUsed"] as? Int ?? 0,
      "snoozedMinutes": record["snoozedMinutes"] as? Int ?? 0,
    ])
    root["configurations"] = configs
    root["instances"] = all
    root["events"] = events
    data = root
  }
}

@available(iOS 26.0, *)
struct FiveMoreOpenChallengeIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Open challenge"
  static var openAppWhenRun: Bool = true
  @Parameter(title: "Alarm") var systemID: String

  init() { systemID = "" }
  init(systemID: String) { self.systemID = systemID }

  func perform() async throws -> some IntentResult {
    await MainActor.run { _ = FiveMoreAlarmStore.markFired(systemID: systemID) }
    // Do not stop here. Dart will call dismiss only after solving the challenge.
    return .result()
  }
}

@available(iOS 26.0, *)
struct FiveMoreSystemStopIntent: LiveActivityIntent {
  static var title: LocalizedStringResource = "Stop alarm"
  static var openAppWhenRun: Bool = false
  @Parameter(title: "Alarm") var systemID: String

  init() { systemID = "" }
  init(systemID: String) { self.systemID = systemID }

  func perform() async throws -> some IntentResult {
    // AlarmKit itself handles its Stop action; this intent only records it.
    await MainActor.run {
      if let record = FiveMoreAlarmStore.instances[systemID],
        let until = record["appStopUntil"] as? NSNumber,
        until.int64Value > FiveMoreAlarmStore.now() { return }
      let id = FiveMoreAlarmStore.instances[systemID]?["id"] as? String ?? ""
      let normal = FiveMoreAlarmStore.configurations[id]?["dismissalMode"] as? String == "normal"
      FiveMoreAlarmStore.finish(systemID: systemID, type: normal ? "dismissed" : "emergency_dismissed")
    }
    return .result()
  }
}

@available(iOS 26.0, *)
@MainActor
private final class FiveMoreAlarmEngine {
  private let manager = AlarmManager.shared
  private var updatesTask: Task<Void, Never>?
  private var mutationInProgress = false

  init() {
    updatesTask = Task { [weak self] in
      guard let self else { return }
      for await alarms in manager.alarmUpdates {
        if Task.isCancelled { return }
        self.observe(alarms)
      }
    }
  }

  deinit { updatesTask?.cancel() }

  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) async {
    let args = call.arguments as? [String: Any] ?? [:]
    do {
      switch call.method {
      case "status": result(try status())
      case "restoreAlarms": result(["ok": false, "error": "unsupported_permission"])
      case "requestPermissions":
        result(try await requestPermission(args["target"] as? String))
      case "getRingingAlarm": result(try ringingAlarm())
      case "getSnoozedAlarms": result(try snoozedAlarms())
      case "drainEvents": result(FiveMoreAlarmStore.drainEvents())
      case "ackEvents":
        FiveMoreAlarmStore.acknowledgeEvents(args["eventIds"] as? [String] ?? [])
        result(["ok": true])
      case "schedule", "cancel", "snooze", "dismiss", "testAlarm", "cancelTestAlarm":
        guard !mutationInProgress else {
          result(["ok": false, "error": NSLocalizedString("Wait for the previous action to finish.", comment: "")])
          return
        }
        mutationInProgress = true
        defer { mutationInProgress = false }
        switch call.method {
        case "schedule": result(try await schedule(args))
        case "cancel": result(try cancel(args))
        case "snooze": result(try await snooze(args))
        case "dismiss": result(try dismiss(args))
        case "cancelTestAlarm": result(try cancelTestAlarm(args))
        default: result(try await testAlarm(args))
        }
      default: result(FlutterMethodNotImplemented)
      }
    } catch {
      result(["ok": false, "error": error.localizedDescription])
    }
  }

  private func requestPermission(_ target: String?) async throws -> [String: Any] {
    guard target == nil || target == "notifications" || target == "exactAlarms" else {
      var response = try status()
      response["ok"] = false
      response["error"] = "settings_unavailable"
      response["message"] = NSLocalizedString("This setting is unavailable within the iOS app.", comment: "")
      return response
    }
    if manager.authorizationState == .denied {
      guard let url = URL(string: UIApplication.openSettingsURLString),
        await UIApplication.shared.open(url, options: [:]) else {
        var response = try status()
        response["ok"] = false
        response["error"] = "settings_unavailable"
        return response
      }
    } else {
      _ = try await manager.requestAuthorization()
    }
    // Opening Settings is not proof that authorization was granted. Dart rechecks on resume.
    return try status()
  }

  private func status() throws -> [String: Any] {
    let alarms = try manager.alarms
    observe(alarms)
    let authorized = manager.authorizationState == .authorized
    let activeSystemIDs = Set(alarms.map { $0.id.uuidString })
    if !mutationInProgress {
      FiveMoreAlarmStore.pruneTransientState(liveSystemIDs: activeSystemIDs)
    }
    let instances = FiveMoreAlarmStore.instances
    let configs = FiveMoreAlarmStore.configurations.values.compactMap { saved -> [String: Any]? in
      guard let id = saved["id"] as? String, !id.hasPrefix("preview:") else { return nil }
      var config = saved
      let liveRecords = instances.filter {
        activeSystemIDs.contains($0.key) && $0.value["id"] as? String == id
      }.map { $0.value }
      let snoozeDate = liveRecords.filter { $0["kind"] as? String == "snooze" }
        .compactMap { ($0["nextAt"] as? NSNumber)?.int64Value }.min()
      if let snoozeDate {
        config["nextAt"] = snoozeDate
      } else if !liveRecords.isEmpty, !(config["weekdays"] as? [Int] ?? []).isEmpty,
        let next = FiveMoreAlarmStore.nextDate(config) {
        config["nextAt"] = Int64(next.timeIntervalSince1970 * 1000)
      }
      // Return actual registration separately from the user's desired enabled
      // flag; permission loss must not silently destroy the saved preference.
      config["scheduled"] = !liveRecords.isEmpty
      return config
    }
    var response: [String: Any] = [
      "platform": "ios", "supported": true, "exactAlarms": authorized,
      "notifications": authorized, "fullScreenIntent": authorized,
      "challengeEnforced": false, "scheduledCount": alarms.count,
      "alarms": configs,
    ]
    for (key, record) in instances where activeSystemIDs.contains(key) {
      guard let id = record["id"] as? String, id.hasPrefix("preview:"), id.count > 8,
        ["scheduled", "ringing", "snoozed"].contains(record["state"] as? String ?? ""),
        let config = FiveMoreAlarmStore.configurations[id], config["enabled"] as? Bool == true,
        let source = config["testSourceId"] as? String, !source.isEmpty, !source.hasPrefix("preview:"),
        let started = (config["testStartedAt"] as? NSNumber)?.int64Value,
        let due = (config["testDueAt"] as? NSNumber)?.int64Value,
        started > 0, due >= started else { continue }
      response["activeTest"] = [
        "sourceAlarmId": source, "previewAlarmId": id, "startedAt": started, "dueAt": due,
      ]
      break
    }
    return response
  }

  private func observe(_ alarms: [Alarm]) {
    for alarm in alarms where alarm.state == .alerting {
      FiveMoreAlarmStore.markFired(systemID: alarm.id.uuidString)
    }
  }

  private typealias Alert = (systemID: UUID, record: [String: Any], config: [String: Any])

  // AlarmKit owns the system alerts and Stop controls. Order only the tasks
  // shown inside the app, using the same snapshot for display and actions.
  private func orderedAlerts(_ alarms: [Alarm]) -> [Alert] {
    let instances = FiveMoreAlarmStore.instances
    let configs = FiveMoreAlarmStore.configurations
    var alerts: [Alert] = []
    for alarm in alarms where alarm.state == .alerting {
      guard let record = instances[alarm.id.uuidString],
        record["state"] as? String == "ringing",
        let id = record["id"] as? String,
        let config = configs[id] else { continue }
      alerts.append((alarm.id, record, config))
    }
    func position(_ alert: Alert) -> (Int, Int64, String) {
      let preview = (alert.record["id"] as? String)?.hasPrefix("preview:") == true
      let order = (alert.record["ringOrder"] ?? alert.record["firedAt"]) as? NSNumber
      return (preview ? 1 : 0, order?.int64Value ?? 0, alert.systemID.uuidString)
    }
    return alerts.sorted { position($0) < position($1) }
  }

  private func ringingAlarm() throws -> [String: Any]? {
    let alarms = try manager.alarms
    observe(alarms)
    let alerts = orderedAlerts(alarms)
    guard let first = alerts.first else { return nil }
    var response = first.record
    response["alarm"] = first.config
    response["waitingAlarms"] = alerts.dropFirst().filter {
      ($0.record["id"] as? String)?.hasPrefix("preview:") != true
    }.count
    return response
  }

  private func snoozedAlarms() throws -> [[String: Any]] {
    let alarms = try manager.alarms
    observe(alarms)
    return alarms.compactMap { alarm -> [String: Any]? in
      guard alarm.state != .alerting,
        var record = FiveMoreAlarmStore.instances[alarm.id.uuidString],
        record["kind"] as? String == "snooze", record["state"] as? String == "scheduled",
        let id = record["id"] as? String, let config = FiveMoreAlarmStore.configurations[id] else { return nil }
      record["alarm"] = config
      record["state"] = "snoozed"
      return record
    }.sorted { (($0["nextAt"] as? NSNumber)?.int64Value ?? 0) < (($1["nextAt"] as? NSNumber)?.int64Value ?? 0) }
  }

  private func validate(_ args: [String: Any]) throws -> [String: Any] {
    guard let id = args["id"] as? String, UUID(uuidString: id) != nil,
      let hour = args["hour"] as? Int, (0...23).contains(hour),
      let minute = args["minute"] as? Int, (0...59).contains(minute),
      let days = args["weekdays"] as? [Int], days.allSatisfy({ (1...7).contains($0) }),
      let snooze = args["snoozeMinutes"] as? Int, (1...30).contains(snooze),
      let maximum = args["maxSnoozes"] as? Int, (0...10).contains(maximum)
    else { throw failure(NSLocalizedString("Check the time, repeat days and snooze settings.", comment: "")) }
    let mode = args["dismissalMode"] as? String ?? "challenge"
    guard ["normal", "challenge"].contains(mode) else { throw failure(NSLocalizedString("Check how the alarm is dismissed.", comment: "")) }
    for key in ["vibration", "deleteAfterDismiss"] {
      if let value = args[key] {
        guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
        else { throw failure(NSLocalizedString("Check your alarm settings.", comment: "")) }
      }
    }
    let kind = args["challengeKind"] ?? "math"
    let difficulty = args["difficulty"] ?? "medium"
    guard let kind = kind as? String,
      ["math", "memory", "stroop", "sequence", "mirror", "captcha", "qr", "shake", "maze", "flags", "mixed"].contains(kind),
      let difficulty = difficulty as? String,
      ["easy", "medium", "hard", "extreme"].contains(difficulty)
    else { throw failure(NSLocalizedString("Check the challenge and difficulty.", comment: "")) }
    var escalateOnSnooze = false
    if let value = args["escalateOnSnooze"] {
      // NSNumber can bridge 0/1 to Bool; only CFBoolean is a valid opt-in.
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
      else { throw failure(NSLocalizedString("Check the snooze difficulty setting.", comment: "")) }
      escalateOnSnooze = number.boolValue
    }
    var moveSnoozeButton = false
    if let value = args["moveSnoozeButton"] {
      guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID()
      else { throw failure(NSLocalizedString("Check the moving snooze button setting.", comment: "")) }
      moveSnoozeButton = number.boolValue
    }
    let order = args["mixOrder"] as? [String] ?? []
    let kinds = ["math", "memory", "stroop", "sequence", "mirror", "captcha", "qr", "shake", "maze", "flags"]
    guard order.count <= 12, order.allSatisfy({ kinds.contains($0) }) else { throw failure(NSLocalizedString("Check the challenge order.", comment: "")) }
    let qr = String((args["qrValue"] as? String ?? "").prefix(2048))
    if mode == "challenge" && (kind == "qr" || (kind == "mixed" && order.contains("qr"))) && qr.isEmpty { throw failure(NSLocalizedString("Register a QR code first.", comment: "")) }
    let oneShot = (args["oneShotAt"] as? NSNumber)?.int64Value ?? 0
    if args["enabled"] as? Bool != false && oneShot > 0 && (oneShot <= FiveMoreAlarmStore.now() || !days.isEmpty) { throw failure(NSLocalizedString("Your nap time has passed. Choose a duration again.", comment: "")) }
    let sound = args["sound"] as? String ?? "system"
    if sound != "system" { _ = try FiveMoreExtrasBridge.soundURL(sound) }
    return [
      "dismissalMode": mode, "vibration": args["vibration"] as? Bool ?? true,
      "deleteAfterDismiss": days.isEmpty && args["deleteAfterDismiss"] as? Bool == true,
      "configurationId": args["configurationId"] as? String ?? "",
      "oneShotAt": oneShot, "mixOrder": order, "qrValue": qr,
      "snoozeBudgetMinutes": min(300, max(0, args["snoozeBudgetMinutes"] as? Int ?? (args["maxSnoozes"] as? Int ?? 3) * (args["snoozeMinutes"] as? Int ?? 5))),
      "armedAt": args["armedAt"] as? Int64 ?? 0,
      "volumeRampSeconds": args["volumeRampSeconds"] as? Int ?? 10,
      "sound": sound, "soundLabel": args["soundLabel"] as? String ?? NSLocalizedString("System alarm sound", comment: ""),
      "id": id, "title": String((args["title"] as? String ?? "").prefix(100)),
      "hour": hour, "minute": minute, "weekdays": Array(Set(days)).sorted(),
      "enabled": args["enabled"] as? Bool ?? true, "snoozeMinutes": snooze,
      "background": FiveMoreExtrasBridge.backgroundName(args["background"]),
      "backgroundFrame": FiveMoreExtrasBridge.backgroundFrame(args["backgroundFrame"]),
      "maxSnoozes": maximum, "challengeKind": kind, "difficulty": difficulty,
      "escalateOnSnooze": escalateOnSnooze,
      "moveSnoozeButton": moveSnoozeButton,
    ]
  }

  private func configuration(
    _ config: [String: Any], systemID: UUID, schedule: Alarm.Schedule
  ) -> AlarmManager.AlarmConfiguration<FiveMoreAlarmMetadata> {
    let title = (config["title"] as? String ?? "").trimmingCharacters(in: .whitespaces)
    var components = DateComponents()
    components.hour = config["hour"] as? Int ?? 0
    components.minute = config["minute"] as? Int ?? 0
    let time = DateFormatter.localizedString(from: Calendar.current.date(from: components) ?? Date(), dateStyle: .none, timeStyle: .short)
    let alarmTitle: LocalizedStringResource
    if (config["id"] as? String)?.hasPrefix("preview:") == true {
      alarmTitle = "Test alarm"
    } else {
      alarmTitle = title.isEmpty ? "Alarm for \(time)" : "\(title)"
    }
    let alert = AlarmPresentation.Alert(
      title: alarmTitle,
      stopButton: AlarmButton(text: "Stop", textColor: .white, systemImageName: "stop.circle"),
      secondaryButton: AlarmButton(text: config["dismissalMode"] as? String == "normal" ? "Open" : "Challenge", textColor: .black, systemImageName: "alarm"),
      secondaryButtonBehavior: .custom
    )
    let attributes = AlarmAttributes(
      presentation: AlarmPresentation(alert: alert),
      metadata: FiveMoreAlarmMetadata(logicalID: config["id"] as? String ?? ""),
      tintColor: Color(red: 0.95, green: 0.79, blue: 0.42)
    )
    return AlarmManager.AlarmConfiguration(
      schedule: schedule, attributes: attributes,
      stopIntent: FiveMoreSystemStopIntent(systemID: systemID.uuidString),
      secondaryIntent: FiveMoreOpenChallengeIntent(systemID: systemID.uuidString),
      sound: (config["sound"] as? String ?? "system") == "system" ? .default : .named(FiveMoreExtrasBridge.soundName(config["sound"] as? String ?? "system"))
    )
  }

  private func schedule(_ args: [String: Any]) async throws -> [String: Any] {
    var config = try validate(args)
    let id = config["id"] as! String
    try requireIdle(id)
    if config["enabled"] as? Bool == false {
      _ = try cancel(["id": id])
      var configs = FiveMoreAlarmStore.configurations
      configs[id] = config
      FiveMoreAlarmStore.configurations = configs
      return ["ok": true, "alarm": config]
    }
    guard manager.authorizationState == .authorized else {
      throw failure(NSLocalizedString("Allow alarms in iOS Settings.", comment: ""))
    }
    let days = config["weekdays"] as! [Int]
    let weekdays: [Locale.Weekday] = [.monday, .tuesday, .wednesday, .thursday, .friday, .saturday, .sunday]
    let relative = Alarm.Schedule.Relative(
      time: .init(hour: config["hour"] as! Int, minute: config["minute"] as! Int),
      repeats: days.isEmpty ? .never : .weekly(days.map { weekdays[$0 - 1] })
    )
    guard let next = FiveMoreAlarmStore.nextDate(config) else {
      throw failure(NSLocalizedString("Couldn’t determine the next alarm time.", comment: ""))
    }
    let nextAt = Int64(next.timeIntervalSince1970 * 1000)
    config["nextAt"] = nextAt
    let previousInstances = FiveMoreAlarmStore.instances.filter { $0.value["id"] as? String == id }
    let previousSystemIDs = Set(previousInstances.keys)
    let previousAlarms = try manager.alarms.filter { previousSystemIDs.contains($0.id.uuidString) }
    let uuid = UUID()
    // Schedule first: a failed replacement must not erase the saved config.
    _ = try await manager.schedule(id: uuid, configuration: configuration(config, systemID: uuid, schedule: ((config["oneShotAt"] as? NSNumber)?.int64Value ?? 0) > 0 ? .fixed(next) : .relative(relative)))
    do {
      for old in previousAlarms { try manager.cancel(id: old.id) }
    } catch {
      try? manager.cancel(id: uuid)
      throw error
    }
    var configs = FiveMoreAlarmStore.configurations
    configs[id] = config
    FiveMoreAlarmStore.configurations = configs
    var instances = FiveMoreAlarmStore.instances
    for key in previousSystemIDs { instances.removeValue(forKey: key) }
    instances[uuid.uuidString] = [
      "id": id, "kind": "base", "state": "scheduled", "snoozesUsed": 0,
      "configurationId": config["configurationId"] as? String ?? "",
      "nextAt": nextAt,
    ]
    FiveMoreAlarmStore.instances = instances
    return ["ok": true, "alarm": config, "nextAt": nextAt]
  }

  private func cancel(_ args: [String: Any]) throws -> [String: Any] {
    guard let id = args["id"] as? String else { throw failure(NSLocalizedString("No alarm specified.", comment: "")) }
    try requireIdle(id)
    let existing = try manager.alarms
    var instances = FiveMoreAlarmStore.instances
    let selected = instances.filter { $0.value["id"] as? String == id }
    for (key, _) in selected {
      guard let uuid = UUID(uuidString: key) else { continue }
      if existing.contains(where: { $0.id == uuid }) { try manager.cancel(id: uuid) }
      instances.removeValue(forKey: key)
    }
    FiveMoreAlarmStore.instances = instances
    var configs = FiveMoreAlarmStore.configurations
    var config = configs[id] ?? ["id": id]
    config["enabled"] = false
    config.removeValue(forKey: "nextAt")
    configs[id] = config
    FiveMoreAlarmStore.configurations = configs
    return ["ok": true, "alarm": config]
  }

  private func active(_ id: String, occurrence: String?, includeSnoozed: Bool = false) throws -> Alert {
    let alarms = try manager.alarms
    observe(alarms)
    if let current = orderedAlerts(alarms).first, current.record["id"] as? String == id,
      occurrence == nil || current.record["occurrenceId"] as? String == occurrence {
      return current
    }
    if includeSnoozed {
      for alarm in alarms {
        if let record = FiveMoreAlarmStore.instances[alarm.id.uuidString],
          record["kind"] as? String == "snooze", record["state"] as? String == "scheduled",
          occurrence == nil || record["occurrenceId"] as? String == occurrence,
          record["id"] as? String == id, let config = FiveMoreAlarmStore.configurations[id] {
          return (alarm.id, record, config)
        }
      }
    }
    throw failure(NSLocalizedString("This alarm has already ended.", comment: ""))
  }

  private func snooze(_ args: [String: Any]) async throws -> [String: Any] {
    guard let id = args["id"] as? String else { throw failure(NSLocalizedString("No alarm specified.", comment: "")) }
    guard let occurrence = args["occurrenceId"] as? String else { return ["ok": false, "error": "not_ringing"] }
    let (currentID, record, config) = try active(id, occurrence: occurrence)
    let used = record["snoozesUsed"] as? Int ?? 0
    guard used == args["generation"] as? Int else { return ["ok": false, "error": "not_ringing"] }
    let baseMinutes = config["snoozeMinutes"] as? Int ?? 5
    let budget = config["snoozeBudgetMinutes"] as? Int ?? (config["maxSnoozes"] as? Int ?? 3) * baseMinutes
    let spent = record["snoozedMinutes"] as? Int ?? used * baseMinutes
    let minutes = args["minutes"] as? Int ?? min(baseMinutes, budget - spent)
    guard minutes <= budget - spent else { throw failure(NSLocalizedString("No snooze time left.", comment: "")) }
    guard (1...30).contains(minutes) else { throw failure(NSLocalizedString("Choose a snooze between 1 and 30 minutes.", comment: "")) }
    let next = Date().addingTimeInterval(TimeInterval(minutes * 60))
    let nextAt = Int64(next.timeIntervalSince1970 * 1000)
    let uuid = UUID()
    // A separate fixed alarm leaves the original weekly schedule intact.
    _ = try await manager.schedule(id: uuid, configuration: configuration(config, systemID: uuid, schedule: .fixed(next)))
    let stopGuard = FiveMoreAlarmStore.now() + 15_000
    FiveMoreAlarmStore.suppressSystemStop(currentID.uuidString, until: stopGuard)
    do { try manager.stop(id: currentID) }
    catch {
      FiveMoreAlarmStore.suppressSystemStop(currentID.uuidString, until: nil)
      try? manager.cancel(id: uuid)
      throw error
    }
    var instances = FiveMoreAlarmStore.instances
    var previous = record
    previous["state"] = "snoozed"
    previous["ignoreAlertsUntil"] = FiveMoreAlarmStore.now() + 15_000
    previous["appStopUntil"] = stopGuard
    if record["kind"] as? String == "base" {
      instances[currentID.uuidString] = previous
    } else {
      instances.removeValue(forKey: currentID.uuidString)
    }
    var nextRecord = record
    nextRecord["kind"] = "snooze"
    nextRecord["state"] = "scheduled"
    nextRecord["snoozesUsed"] = used + 1
    nextRecord["snoozedMinutes"] = spent + minutes
    nextRecord["nextAt"] = nextAt
    instances[uuid.uuidString] = nextRecord
    FiveMoreAlarmStore.instances = instances
    FiveMoreAlarmStore.appendEvent(nextRecord, type: "snoozed", nextAt: nextAt)
    return ["ok": true, "alarm": config, "snoozesUsed": used + 1, "nextAt": nextAt]
  }

  private func dismiss(_ args: [String: Any]) throws -> [String: Any] {
    guard let id = args["id"] as? String else { throw failure(NSLocalizedString("No alarm specified.", comment: "")) }
    let (uuid, record, config) = try active(id, occurrence: args["occurrenceId"] as? String, includeSnoozed: true)
    if let occurrence = args["occurrenceId"] as? String {
      guard record["occurrenceId"] as? String == occurrence,
        record["snoozesUsed"] as? Int == args["generation"] as? Int else { throw failure(NSLocalizedString("This alarm has changed. Open it again.", comment: "")) }
    }
    FiveMoreAlarmStore.suppressSystemStop(uuid.uuidString, until: FiveMoreAlarmStore.now() + 15_000)
    do {
      if record["state"] as? String == "scheduled" { try manager.cancel(id: uuid) }
      else { try manager.stop(id: uuid) }
    }
    catch {
      FiveMoreAlarmStore.suppressSystemStop(uuid.uuidString, until: nil)
      throw error
    }
    FiveMoreAlarmStore.finish(
      systemID: uuid.uuidString,
      type: args["emergency"] as? Bool == true ? "emergency_dismissed" : "dismissed"
    )
    return [
      "ok": true, "alarm": FiveMoreAlarmStore.configurations[id] ?? config,
      "snoozesUsed": record["snoozesUsed"] as? Int ?? 0,
    ]
  }

  private func testAlarm(_ args: [String: Any]) async throws -> [String: Any] {
    guard let delay = testDelaySeconds(args["delaySeconds"]) else {
      return ["ok": false, "error": "invalid_test_delay"]
    }
    guard let id = args["id"] as? String,
      !id.hasPrefix("preview:"),
      var config = FiveMoreAlarmStore.configurations[id] else {
      throw failure(NSLocalizedString("Save the alarm first.", comment: ""))
    }
    try requireIdle(id)
    guard manager.authorizationState == .authorized else {
      throw failure(NSLocalizedString("Allow alarms in iOS Settings.", comment: ""))
    }
    let registered = try manager.alarms
    if registered.contains(where: {
      (FiveMoreAlarmStore.instances[$0.id.uuidString]?["id"] as? String)?.hasPrefix("preview:") == true
    }) {
      return ["ok": false, "error": "test_alarm_active"]
    }
    let previewID = "preview:\(UUID().uuidString)"
    config["id"] = previewID
    config["weekdays"] = [Int]()
    config["enabled"] = true
    config["title"] = NSLocalizedString("Test alarm", comment: "")
    let startedAt = FiveMoreAlarmStore.now()
    let next = Date(timeIntervalSince1970: Double(startedAt) / 1000).addingTimeInterval(TimeInterval(delay))
    let nextAt = Int64(next.timeIntervalSince1970 * 1000)
    config["nextAt"] = nextAt
    config["testSourceId"] = id
    config["testStartedAt"] = startedAt
    config["testDueAt"] = nextAt
    let uuid = UUID()
    var configs = FiveMoreAlarmStore.configurations
    configs[previewID] = config
    var instances = FiveMoreAlarmStore.instances
    instances[uuid.uuidString] = [
      "id": previewID, "kind": "preview", "state": "scheduled", "snoozesUsed": 0,
      "nextAt": nextAt,
    ]
    // Save both pieces together before suspension: a process exit after AlarmKit
    // accepts the schedule must still leave the preview identity recoverable.
    var root = FiveMoreAlarmStore.data
    root["configurations"] = configs
    root["instances"] = instances
    FiveMoreAlarmStore.data = root
    do {
      _ = try await manager.schedule(id: uuid, configuration: configuration(config, systemID: uuid, schedule: .fixed(next)))
    } catch {
      var rollback = FiveMoreAlarmStore.data
      var savedConfigs = FiveMoreAlarmStore.configurations
      var savedInstances = FiveMoreAlarmStore.instances
      savedConfigs.removeValue(forKey: previewID)
      savedInstances.removeValue(forKey: uuid.uuidString)
      rollback["configurations"] = savedConfigs
      rollback["instances"] = savedInstances
      FiveMoreAlarmStore.data = rollback
      throw error
    }
    return ["ok": true, "alarm": config, "nextAt": nextAt]
  }

  private func testDelaySeconds(_ value: Any?) -> Int? {
    guard let value else { return 20 }
    guard let number = value as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID(),
      !["f", "d"].contains(String(cString: number.objCType)) else { return nil }
    let seconds = number.int64Value
    guard (1...60).contains(seconds), number.doubleValue == Double(seconds) else { return nil }
    return Int(seconds)
  }

  /// Preview-only and idempotent. No ordinary configuration is disabled or rewritten.
  private func cancelTestAlarm(_ args: [String: Any]) throws -> [String: Any] {
    guard let id = args["id"] as? String, id.hasPrefix("preview:"), id.count > 8 else {
      return ["ok": false, "error": "invalid_test_id"]
    }
    let existing = try manager.alarms
    observe(existing)
    let selected = FiveMoreAlarmStore.instances.filter { $0.value["id"] as? String == id }
    for (key, _) in selected {
      guard let uuid = UUID(uuidString: key),
        let alarm = existing.first(where: { $0.id == uuid }) else { continue }
      if alarm.state == .alerting {
        FiveMoreAlarmStore.suppressSystemStop(key, until: FiveMoreAlarmStore.now() + 15_000)
        do { try manager.stop(id: uuid) }
        catch {
          FiveMoreAlarmStore.suppressSystemStop(key, until: nil)
          throw error
        }
        FiveMoreAlarmStore.finish(systemID: key, type: "emergency_dismissed")
      } else {
        try manager.cancel(id: uuid)
      }
    }
    var instances = FiveMoreAlarmStore.instances
    for key in selected.keys { instances.removeValue(forKey: key) }
    FiveMoreAlarmStore.instances = instances
    var configs = FiveMoreAlarmStore.configurations
    configs.removeValue(forKey: id)
    FiveMoreAlarmStore.configurations = configs
    return ["ok": true]
  }

  private func failure(_ message: String) -> NSError {
    NSError(domain: "five_more.alarm", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }

  private func requireIdle(_ id: String) throws {
    let alarms = try manager.alarms
    for alarm in alarms {
      guard let record = FiveMoreAlarmStore.instances[alarm.id.uuidString],
        record["id"] as? String == id else { continue }
      if alarm.state == .alerting || record["kind"] as? String == "snooze" {
        throw failure(NSLocalizedString("Finish the current alarm or snooze first.", comment: ""))
      }
    }
  }
}
#endif

// Optional morning audio and bedtime notifications; alarm playback is independent.
import AVFoundation
import UserNotifications
import UniformTypeIdentifiers

@MainActor
final class FiveMoreExtrasBridge: NSObject, UIDocumentPickerDelegate, UNUserNotificationCenterDelegate {
  private var recordingLimit: TimeInterval = 300
  private var recordingStop: DispatchWorkItem?
  private var recorder: AVAudioRecorder?
  private var player: AVAudioPlayer?
  private var recordURL: URL?
  private var pickerResult: FlutterResult?
  private var pickingBackground = false
  private var bedtimeOpen = false
  private let channel: FlutterMethodChannel
  private static var noteDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("MorningNotes", isDirectory: true)
  }
  private static var soundDirectory: URL {
    FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Sounds", isDirectory: true)
  }
  private static var backgroundDirectory: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("AlarmBackgrounds", isDirectory: true)
  }
  static func backgroundName(_ value: Any?) -> String {
    guard let name = value as? String, name.count == 40, name.hasSuffix(".jpg"), UUID(uuidString: String(name.dropLast(4))) != nil else { return "" }
    return name
  }
  static func backgroundFrame(_ value: Any?) -> [String: Any] {
    let raw = value as? [String: Any] ?? [:]
    func number(_ key: String, _ fallback: Double, _ lower: Double, _ upper: Double) -> Double {
      guard let value = raw[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(), value.doubleValue.isFinite else { return fallback }
      return min(upper, max(lower, value.doubleValue))
    }
    return ["x": number("x", 0.5, 0, 1), "y": number("y", 0.5, 0, 1),
      "zoom": number("zoom", 1, 1, 4), "turns": Int(number("turns", 0, 0, 3))]
  }
  private static func importBackground(_ source: URL) throws -> String {
    let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard size > 0, size <= 20 * 1024 * 1024 else { throw NSError(domain: "background", code: 1, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Choose an image of 20 MB or less.", comment: "")]) }
    let options = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let image = CGImageSourceCreateWithURL(source as CFURL, options),
      let thumbnail = CGImageSourceCreateThumbnailAtIndex(image, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 1600,
      ] as CFDictionary),
      let data = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.85), data.count <= 4 * 1024 * 1024 else {
      throw NSError(domain: "background", code: 2, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Couldn’t read the photo. Try a JPEG or PNG.", comment: "")])
    }
    try FileManager.default.createDirectory(at: backgroundDirectory, withIntermediateDirectories: true)
    var directory = backgroundDirectory
    var values = URLResourceValues(); values.isExcludedFromBackup = true
    try directory.setResourceValues(values)
    let name = "\(UUID().uuidString).jpg"
    let destination = backgroundDirectory.appendingPathComponent(name)
    try data.write(to: destination, options: .atomic)
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
    return name
  }
  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "five_more/extras", binaryMessenger: messenger)
    super.init()
    UNUserNotificationCenter.current().delegate = self
    NotificationCenter.default.addObserver(self, selector: #selector(stopRecordingInBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      Task { @MainActor in
        do { try await self.handle(call, result: result) }
        catch { result(FlutterError(code: "extras_error", message: error.localizedDescription, details: nil)) }
      }
    }
  }
  @objc private func stopRecordingInBackground() {
    recordingStop?.cancel()
    recorder?.stop()
    if player == nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
  }
  private func scheduleRecordingStop() {
    recordingStop?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.stopRecordingInBackground() }
    recordingStop = work
    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, recordingLimit - (recorder?.currentTime ?? 0)), execute: work)
  }
  private func fail(_ text: String) -> NSError { NSError(domain: "FiveMoreExtras", code: 1, userInfo: [NSLocalizedDescriptionKey: text]) }
  private func idleAudio() throws {
    #if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
    if #available(iOS 26.0, *), FiveMoreAlarmStore.instances.values.contains(where: { $0["state"] as? String == "ringing" }) { throw fail(NSLocalizedString("Dismiss the alarm before recording or playing a message.", comment: "")) }
    #endif
  }
  private func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) async throws {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "languageSettings":
      guard let url = URL(string: UIApplication.openSettingsURLString),
            await UIApplication.shared.open(url) else {
        throw fail(NSLocalizedString("Couldn’t open Settings.", comment: ""))
      }
      result(nil)
    case "version":
      result("\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))")
    case "listNotes":
      let files = (try? FileManager.default.contentsOfDirectory(at: Self.noteDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
      let notes: [[String: Any]] = files.compactMap { url in
        guard url.pathExtension == "m4a", let audio = try? AVAudioFile(forReading: url), audio.length > 0 else { return nil }
        let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
        return ["file": url.lastPathComponent, "at": Int64(at.timeIntervalSince1970 * 1000), "seconds": Int(Double(audio.length) / audio.processingFormat.sampleRate)]
      }
      result(notes)
    case "bedtimeState":
      let center = UNUserNotificationCenter.current()
      let requests = await center.pendingNotificationRequests()
      let settings = await center.notificationSettings()
      let scheduled = requests.contains { $0.identifier == "five-more-bedtime" }
      let allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
      let error: Any = scheduled && !allowed ? NSLocalizedString("Allow bedtime notifications in iOS Settings.", comment: "") : NSNull()
      result(["enabled": scheduled && allowed, "error": error])
    case "takeBedtimeOpen": result(bedtimeOpen); bedtimeOpen = false
    case "bedtime":
      let enabled = args["enabled"] as? Bool == true
      let hour = args["hour"] as? Int ?? 23, minute = args["minute"] as? Int ?? 0
      guard (0...23).contains(hour), (0...59).contains(minute) else { throw fail(NSLocalizedString("Check the reminder time.", comment: "")) }
      let center = UNUserNotificationCenter.current()
      if enabled {
        guard try await center.requestAuthorization(options: [.alert, .sound]) else { throw fail(NSLocalizedString("Allow app notifications in iOS Settings.", comment: "")) }
        let content = UNMutableNotificationContent()
        content.title = NSString.localizedUserNotificationString(forKey: "Time to wind down", arguments: nil)
        content.body = NSString.localizedUserNotificationString(forKey: "Listen to your morning message before bed.", arguments: nil)
        content.sound = .default
        content.userInfo = ["bedtime": true]
        try await center.add(UNNotificationRequest(identifier: "five-more-bedtime", content: content, trigger: UNCalendarNotificationTrigger(dateMatching: DateComponents(hour: hour, minute: minute), repeats: true)))
      } else { center.removePendingNotificationRequests(withIdentifiers: ["five-more-bedtime"]) }
      result(nil)
    case "startRecording":
      try idleAudio()
      guard recorder == nil else { throw fail(NSLocalizedString("Recording already started.", comment: "")) }
      let allowed = await withCheckedContinuation { continuation in AVAudioApplication.requestRecordPermission { continuation.resume(returning: $0) } }
      guard allowed else { throw fail(NSLocalizedString("Allow microphone access in app settings.", comment: "")) }
      try idleAudio()
      player?.stop(); player = nil
      try FileManager.default.createDirectory(at: Self.noteDirectory, withIntermediateDirectories: true)
      var noteFolder = Self.noteDirectory
      var protection = URLResourceValues(); protection.isExcludedFromBackup = true
      try noteFolder.setResourceValues(protection)
      let url = Self.noteDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playAndRecord, options: [.defaultToSpeaker, .mixWithOthers])
      try session.setActive(true)
      let next = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 22050, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000])
      recordingLimit = 300
      guard next.record() else { throw fail(NSLocalizedString("Couldn’t start recording.", comment: "")) }
      recorder = next; recordURL = url; scheduleRecordingStop(); result(nil)
    case "extendRecording":
      guard let current = recorder, current.isRecording else { throw fail(NSLocalizedString("Recording already finished.", comment: "")) }
      recordingLimit += 300
      scheduleRecordingStop()
      result(nil)
    case "timeZone": result(TimeZone.current.identifier)
    case "readNote":
      let url = try localNote(args["file"])
      let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size <= 20_000_000 else { throw fail(NSLocalizedString("This recording is too large.", comment: "")) }
      let data = try Data(contentsOf: url)
      guard data.count <= 20_000_000 else { throw fail(NSLocalizedString("This recording is too large.", comment: "")) }
      result(FlutterStandardTypedData(bytes: data))
    case "writeNote":
      let url = try localNote(args["file"])
      guard let data = args["bytes"] as? FlutterStandardTypedData, data.data.count <= 20_000_000 else { throw fail(NSLocalizedString("Invalid recording.", comment: "")) }
      try FileManager.default.createDirectory(at: Self.noteDirectory, withIntermediateDirectories: true)
      if !FileManager.default.fileExists(atPath: url.path) { try data.data.write(to: url, options: .atomic) }
      result(nil)
    case "stopRecording":
      recordingStop?.cancel()
      guard let current = recorder, let url = recordURL else { result(nil); return }
      let seconds = max(0, Int(current.currentTime))
      let fileSeconds = (try? AVAudioFile(forReading: url)).map { Int(Double($0.length) / $0.processingFormat.sampleRate) } ?? seconds
      current.stop(); recorder = nil
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      result(["file": url.lastPathComponent, "seconds": max(seconds, fileSeconds)])
    case "stopAudio":
      player?.stop(); player = nil
      if recorder == nil { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
      result(nil)
    case "playNote": try play(try localNote(args["file"])); result(nil)
    case "deleteNote":
      player?.stop(); player = nil
      let url = try localNote(args["file"])
      if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }; result(nil)
    case "previewSound":
      let sound = args["sound"] as? String ?? "classic"
      try play(try Self.soundURL(sound == "system" ? "classic" : sound))
      let preview = player
      DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
        guard let self, self.player === preview else { return }
        self.player?.stop(); self.player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
      }
      result(nil)
    case "readBackground":
      let name = Self.backgroundName(args["file"])
      guard !name.isEmpty else { result(nil); return }
      let file = Self.backgroundDirectory.appendingPathComponent(name)
      guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 4 * 1024 * 1024,
        let bytes = try? Data(contentsOf: file) else { result(nil); return }
      result(FlutterStandardTypedData(bytes: bytes))
    case "pickSound", "pickBackground":
      guard pickerResult == nil else { throw fail(NSLocalizedString("The file picker is already open.", comment: "")) }
      pickingBackground = call.method == "pickBackground"
      let picker = UIDocumentPickerViewController(forOpeningContentTypes: pickingBackground ? [.image] : [.audio], asCopy: true)
      picker.delegate = self
      guard let root = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow?.rootViewController }).first else { throw fail(NSLocalizedString("Couldn’t open the file picker.", comment: "")) }
      var presenter = root
      while let next = presenter.presentedViewController { presenter = next }
      pickerResult = result; presenter.present(picker, animated: true)
    default: result(FlutterMethodNotImplemented)
    }
  }
  private func localNote(_ value: Any?) throws -> URL {
    guard let name = value as? String, name.hasSuffix(".m4a"), UUID(uuidString: String(name.dropLast(4))) != nil else { throw fail(NSLocalizedString("Recording not found.", comment: "")) }
    return Self.noteDirectory.appendingPathComponent(name)
  }
  private func play(_ url: URL) throws {
    try idleAudio()
    player?.stop()
    let session = AVAudioSession.sharedInstance()
    try session.setCategory(.playback, options: [.mixWithOthers]); try session.setActive(true)
    player = try AVAudioPlayer(contentsOf: url)
    guard player?.play() == true else { throw fail(NSLocalizedString("Couldn’t play the recording.", comment: "")) }
  }
  static func soundName(_ sound: String) -> String {
    sound.hasPrefix("file:") ? String(sound.dropFirst(5)) : "\(sound == "classic" ? "alarm_tone" : sound).wav"
  }
  static func soundURL(_ sound: String) throws -> URL {
    let name = soundName(sound)
    guard !name.contains("/"), !name.contains("..") else { throw NSError(domain: "sound", code: 1) }
    try FileManager.default.createDirectory(at: soundDirectory, withIntermediateDirectories: true)
    var soundFolder = soundDirectory
    var protection = URLResourceValues(); protection.isExcludedFromBackup = true
    try soundFolder.setResourceValues(protection)
    let destination = soundDirectory.appendingPathComponent(name)
    if FileManager.default.fileExists(atPath: destination.path) { return destination }
    guard ["classic", "sunrise", "arcade", "pulse"].contains(sound), let source = Bundle.main.url(forResource: name, withExtension: nil, subdirectory: "Sounds") else { throw NSError(domain: "sound", code: 2, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("This alarm sound is unavailable. Choose it again.", comment: "")]) }
    try FileManager.default.copyItem(at: source, to: destination)
    try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
    return destination
  }
  func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { pickerResult?(nil); pickerResult = nil }
  func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    guard let result = pickerResult else { return }
    pickerResult = nil
    guard let source = urls.first else { result(nil); return }
    let security = source.startAccessingSecurityScopedResource()
    defer { if security { source.stopAccessingSecurityScopedResource() } }
    if pickingBackground {
      pickingBackground = false
      do { result(try Self.importBackground(source)) }
      catch { result(FlutterError(code: "background_file", message: error.localizedDescription, details: nil)) }
      return
    }
    var destination: URL?
    do {
      let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
      guard size > 0, size <= 40 * 1024 * 1024 else { throw fail(NSLocalizedString("Choose an audio file of 40 MB or less.", comment: "")) }
      let input = try AVAudioFile(forReading: source)
      guard (1...2).contains(input.processingFormat.channelCount), input.processingFormat.sampleRate > 0, input.processingFormat.sampleRate <= 192000 else { throw fail(NSLocalizedString("Choose a mono or stereo recording.", comment: "")) }
      let frames = min(input.length, AVAudioFramePosition(input.processingFormat.sampleRate * 29))
      guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(frames)) else { throw fail(NSLocalizedString("This file has no audio.", comment: "")) }
      try input.read(into: buffer)
      try FileManager.default.createDirectory(at: Self.soundDirectory, withIntermediateDirectories: true)
      var soundFolder = Self.soundDirectory
      var protection = URLResourceValues(); protection.isExcludedFromBackup = true
      try soundFolder.setResourceValues(protection)
      let target = Self.soundDirectory.appendingPathComponent("\(UUID().uuidString).caf")
      destination = target
      let output = try AVAudioFile(forWriting: target, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: input.processingFormat.sampleRate, AVNumberOfChannelsKey: input.processingFormat.channelCount, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false], commonFormat: input.processingFormat.commonFormat, interleaved: input.processingFormat.isInterleaved)
      try output.write(from: buffer)
      result(["sound": "file:\(target.lastPathComponent)", "label": String(source.lastPathComponent.prefix(80))])
    } catch { if let destination { try? FileManager.default.removeItem(at: destination) }; result(FlutterError(code: "audio_file", message: NSLocalizedString("Couldn’t read this audio file. Try MP3, M4A or WAV.", comment: ""), details: nil)) }
  }
  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
    Task { @MainActor in
      if response.notification.request.content.userInfo["bedtime"] as? Bool == true {
        self.bedtimeOpen = true
        self.channel.invokeMethod("bedtimeOpened", arguments: nil)
      }
      completionHandler()
    }
  }
  nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) { completionHandler([.banner, .sound]) }
}
