import Foundation

/// Device fields required on every stats receipt (and hello).
public struct PusherDeviceFields {
  public let isEmulator: Bool
  public let debugMode: Bool
  public let appVersionCode: String
  public let osVersion: String
  public let appVersion: String
  public let brand: String
  public let model: String

  public init(
    isEmulator: Bool,
    debugMode: Bool,
    appVersionCode: String,
    osVersion: String,
    appVersion: String,
    brand: String,
    model: String
  ) {
    self.isEmulator = isEmulator
    self.debugMode = debugMode
    self.appVersionCode = appVersionCode
    self.osVersion = osVersion
    self.appVersion = appVersion
    self.brand = brand
    self.model = model
  }
}

/// Persists project keys and install id. Uses App Group when available (NSE).
public enum PusherConfig {
  public static let projectIdKey = "pusher.project_id"
  public static let statsKeyKey = "pusher.stats_key"
  public static let clientIdKey = "pusher.clientId"
  public static let clientKey = "pusher.client"
  /// Pre-clientId install id key; migrated into [clientIdKey] on read.
  private static let legacyClientIdKey = "pusher.device_id"
  public static let isEmulatorKey = "pusher.is_emulator"
  public static let debugModeKey = "pusher.debug_mode"
  public static let appVersionCodeKey = "pusher.app_version_code"
  public static let osVersionKey = "pusher.os_version"
  public static let appVersionKey = "pusher.app_version"
  public static let brandKey = "pusher.brand"
  public static let modelKey = "pusher.model"
  public static let enableLogsKey = "pusher.enable_logs"
  public static let defaultBaseUrl = "https://stats.pusher.tr"

  /// Plugin version; update manually with pubspec.yaml / podspec.
  public static let sdkVersion = "1.0.0"

  /// UserDefaults for the main app or the shared App Group.
  ///
  /// The main app copies an existing install id into the group. The extension
  /// never mints one.
  public static func defaults() -> UserDefaults {
    guard let suiteName = resolveAppGroupId(),
          let suite = UserDefaults(suiteName: suiteName) else {
      return .standard
    }

    if !isExtension {
      copyMissingKeys(from: .standard, to: suite)
    }

    return suite
  }

  /// True inside the Notification Service Extension.
  private static var isExtension: Bool {
    Bundle.main.bundleURL.pathExtension == "appex"
  }

  /// Fills empty App Group keys from the main app's old store.
  private static func copyMissingKeys(from source: UserDefaults, to suite: UserDefaults) {
    let keys = [
      projectIdKey,
      statsKeyKey,
      clientIdKey,
      clientKey,
      legacyClientIdKey,
      isEmulatorKey,
      debugModeKey,
      appVersionCodeKey,
      osVersionKey,
      appVersionKey,
      brandKey,
      modelKey,
      enableLogsKey,
    ]
    var changed = false

    for key in keys {
      if suite.object(forKey: key) != nil {
        continue
      }

      guard let value = source.object(forKey: key) else {
        continue
      }

      suite.set(value, forKey: key)
      changed = true
    }

    if changed {
      suite.synchronize()
    }
  }

  /// App Group id is always `group.<mainBundleId>`.
  ///
  /// Host must enable that exact group on Runner + Notification Service
  /// Extension entitlements. There is no runtime override.
  public static func resolveAppGroupId() -> String? {
    guard let mainBundleId = mainAppBundleIdentifier() else {
      return nil
    }

    return "group.\(mainBundleId)"
  }

  /// Main app bundle id. Inside an appex, drops the last bundle component.
  public static func mainAppBundleIdentifier() -> String? {
    guard let bundleId = Bundle.main.bundleIdentifier else {
      return nil
    }

    if Bundle.main.bundleURL.pathExtension == "appex" {
      let parts = bundleId.split(separator: ".")
      if parts.count > 1 {
        return parts.dropLast().joined(separator: ".")
      }
    }

    return bundleId
  }

  /// Stores [projectId] and [statsKey] only.
  public static func save(
    projectId: String,
    statsKey: String
  ) {
    let store = defaults()
    store.set(projectId, forKey: projectIdKey)
    store.set(statsKey, forKey: statsKeyKey)
    store.synchronize()
  }

  /// Persists and applies non-error logging for native + NSE.
  public static func setEnableLogs(_ enabled: Bool) {
    let store = defaults()
    store.set(enabled, forKey: enableLogsKey)
    store.synchronize()
    PusherLog.enabled = enabled
  }

  /// Restores `PusherLog.enabled` from defaults (NSE / cold start).
  public static func syncLogging() {
    PusherLog.enabled = defaults().bool(forKey: enableLogsKey)
  }

  public static let pendingQueueKey = "pusher.pending_queue"
  private static let maxPending = 200
  private static let pendingMaxAge: TimeInterval = 48 * 60 * 60
  private static let pendingLock = NSLock()

  /// Persists device fields from hello so NSE receipts can reuse them.
  public static func saveDeviceFields(_ fields: PusherDeviceFields) {
    let store = defaults()
    store.set(fields.isEmulator, forKey: isEmulatorKey)
    store.set(fields.debugMode, forKey: debugModeKey)
    store.set(fields.appVersionCode, forKey: appVersionCodeKey)
    store.set(fields.osVersion, forKey: osVersionKey)
    store.set(fields.appVersion, forKey: appVersionKey)
    store.set(fields.brand, forKey: brandKey)
    store.set(fields.model, forKey: modelKey)
    store.synchronize()
  }

  /// Last saved device fields, or fallback object so receipts are never skipped.
  public static func deviceFields() -> PusherDeviceFields {
    let store = defaults()
    let appVersionCode = trimmed(store.string(forKey: appVersionCodeKey)) ?? "1"
    let osVersion = trimmed(store.string(forKey: osVersionKey)) ?? ProcessInfo.processInfo.operatingSystemVersionString
    let appVersion = trimmed(store.string(forKey: appVersionKey)) ?? "1.0.0"
    let brand = trimmed(store.string(forKey: brandKey)) ?? "Apple"
    let model = trimmed(store.string(forKey: modelKey)) ?? "iPhone"

    return PusherDeviceFields(
      isEmulator: store.bool(forKey: isEmulatorKey),
      debugMode: store.bool(forKey: debugModeKey),
      appVersionCode: appVersionCode,
      osVersion: osVersion,
      appVersion: appVersion,
      brand: brand,
      model: model
    )
  }

  /// Adds [item] to the disk retry queue. Duplicates preserve their original `at` timestamp
  /// so the 48-hour retry window is measured from first creation; oldest drop at the cap.
  public static func enqueuePending(_ item: PusherPending) {
    pendingLock.lock()
    defer { pendingLock.unlock() }
    let cutoff = Date().addingTimeInterval(-pendingMaxAge)
    let existing = readPending().filter { $0.at > cutoff }
    let match = existing.first { $0.isSame(as: item) }
    let merged = match != nil
      ? PusherPending(kind: item.kind, nid: item.nid, status: item.status, token: item.token, locale: item.locale, at: match!.at)
      : item
    var list = existing.filter { !$0.isSame(as: item) }
    list.append(merged)
    if list.count > maxPending {
      list.removeFirst(list.count - maxPending)
    }
    writePending(list)
    PusherLog.d("enqueued pending \(item.kind.rawValue) total=\(list.count)")
  }

  /// Removes [item] from the disk retry queue once sent or permanently rejected.
  public static func removePending(_ item: PusherPending) {
    pendingLock.lock()
    defer { pendingLock.unlock() }
    let cutoff = Date().addingTimeInterval(-pendingMaxAge)
    let list = readPending().filter { $0.at > cutoff && !$0.isSame(as: item) }
    writePending(list)
  }

  /// Returns non-expired entries waiting in the retry queue without removing them yet.
  public static func drainPending() -> [PusherPending] {
    pendingLock.lock()
    defer { pendingLock.unlock() }
    let cutoff = Date().addingTimeInterval(-pendingMaxAge)
    let list = readPending().filter { $0.at > cutoff }
    writePending(list)
    return list
  }

  private static func readPending() -> [PusherPending] {
    guard let data = defaults().data(forKey: pendingQueueKey),
          let list = try? JSONDecoder().decode([PusherPending].self, from: data) else {
      return []
    }
    return list
  }

  private static func writePending(_ list: [PusherPending]) {
    let store = defaults()
    store.set(try? JSONEncoder().encode(list), forKey: pendingQueueKey)
    store.synchronize()
  }

  public static func projectId() -> String? {
    trimmed(defaults().string(forKey: projectIdKey))
  }

  public static func statsKey() -> String? {
    trimmed(defaults().string(forKey: statsKeyKey))
  }

  /// Fixed API base URL. Not configurable from Flutter.
  public static func baseUrl() -> String {
    return defaultBaseUrl
  }

  public static func resolveClientId() -> String {
    let store = defaults()
    if let existing = trimmed(store.string(forKey: clientIdKey)) {
      let lower = existing.lowercased()
      if lower != existing {
        store.set(lower, forKey: clientIdKey)
        store.synchronize()
      }
      return lower
    }

    if let migrated = trimmed(store.string(forKey: legacyClientIdKey)) {
      let lower = migrated.lowercased()
      store.set(lower, forKey: clientIdKey)
      store.removeObject(forKey: legacyClientIdKey)
      store.synchronize()
      return lower
    }

    if isExtension {
      return ""
    }

    if store !== UserDefaults.standard,
       let legacy = trimmed(UserDefaults.standard.string(forKey: clientIdKey))
        ?? trimmed(UserDefaults.standard.string(forKey: legacyClientIdKey)) {
      let lower = legacy.lowercased()
      store.set(lower, forKey: clientIdKey)
      store.synchronize()
      return lower
    }

    let created = UUID().uuidString.lowercased()
    store.set(created, forKey: clientIdKey)
    store.synchronize()
    return created
  }

  /// Overwrites the persisted install id with the canonical id returned by `/hi`.
  public static func saveClientId(_ clientId: String) {
    guard let clean = trimmed(clientId)?.lowercased() else {
      return
    }
    let store = defaults()
    store.set(clean, forKey: clientIdKey)
    store.removeObject(forKey: legacyClientIdKey)
    store.synchronize()
  }

  /// Persists the hardware/platform device id (`client`) sent with `/hi`.
  public static func saveClient(_ client: String?) {
    guard let clean = trimmed(client), clean.caseInsensitiveCompare("n/a") != .orderedSame else {
      return
    }
    let store = defaults()
    store.set(clean, forKey: clientKey)
    store.synchronize()
  }

  /// Last saved hardware/platform device id (`client`), or nil.
  public static func client() -> String? {
    guard let clean = trimmed(defaults().string(forKey: clientKey)),
          clean.caseInsensitiveCompare("n/a") != .orderedSame else {
      return nil
    }
    return clean
  }

  public static func isReady() -> Bool {
    projectId() != nil && statsKey() != nil
  }

  private static func trimmed(_ value: String?) -> String? {
    guard let value else {
      return nil
    }

    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

/// A hello or receipt waiting to be re-sent. `at` is when it was first queued.
public struct PusherPending: Codable {
  public enum Kind: String, Codable {
    case hello
    case receipt
  }

  public let kind: Kind
  public var nid: String?
  public var status: Int = 0
  public var token: String?
  public var locale: String?
  public var at = Date()

  /// Hello entries collapse to one. Receipts are unique per nid and status.
  func isSame(as other: PusherPending) -> Bool {
    guard kind == other.kind else { return false }
    return kind == .hello || (nid == other.nid && status == other.status)
  }
}
