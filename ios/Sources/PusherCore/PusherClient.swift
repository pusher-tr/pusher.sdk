import Foundation

/// Native signed HTTP client for hello and notification receipts.
///
/// A request that fails on the network, with 408, 429 or 5xx, is saved to a disk
/// queue and retried with jittered backoff for up to 48 hours. Other 4xx answers are final.
public enum PusherClient {
  public static let statusDelivered = 1
  public static let statusOpened = 2

  private static let retryDelays: [TimeInterval] = [30, 120, 600, 1800, 3600]
  private static let queue = DispatchQueue(label: "tr.pusher.sdk.client", qos: .utility)

  /// Touched only on [queue].
  private static var attempt = 0
  private static var retryScheduled = false
  private static var scheduledKeys = Set<String>()

  private static func itemKey(_ item: PusherPending) -> String {
    item.kind == .hello ? "hello" : "r:\(item.nid ?? ""):\(item.status)"
  }

  private static func isValidNid(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 128 else {
      return false
    }
    return value.unicodeScalars.allSatisfy { scalar in
      (scalar >= "A" && scalar <= "Z") ||
      (scalar >= "a" && scalar <= "z") ||
      (scalar >= "0" && scalar <= "9") ||
      scalar == "_" ||
      scalar == "-"
    }
  }

  private struct HttpFailure: Error {
    let code: Int
    let body: String
    let retryAfter: TimeInterval?
  }

  /// Posts device hello. Optional fields come from Flutter device_helpers.
  public static func hello(
    token: String? = nil,
    locale: String? = nil,
    isEmulator: Bool? = nil,
    debugMode: Bool? = nil,
    appVersionCode: String? = nil,
    osVersion: String? = nil,
    appVersion: String? = nil,
    brand: String? = nil,
    model: String? = nil
  ) {
    guard PusherConfig.isReady() else {
      PusherLog.w("hello skip: config not ready")
      return
    }

    if let appVersionCode = trimmed(appVersionCode),
       let isEmulator,
       let debugMode,
       let osVersion = trimmed(osVersion),
       let appVersion = trimmed(appVersion),
       let brand = trimmed(brand),
       let model = trimmed(model) {
      PusherConfig.saveDeviceFields(PusherDeviceFields(
        isEmulator: isEmulator,
        debugMode: debugMode,
        appVersionCode: appVersionCode,
        osVersion: osVersion,
        appVersion: appVersion,
        brand: brand,
        model: model
      ))
    }

    submit(PusherPending(kind: .hello, token: trimmed(token), locale: trimmed(locale)))
  }

  /// Sends everything waiting in the retry queue.
  public static func flushPending() {
    queue.async { flush() }
  }

  /// Posts one receipt when [nid] is valid. [completion] always fires once.
  public static func receipt(
    nid: String,
    status: Int,
    completion: (() -> Void)? = nil
  ) {
    let trimmedNid = nid.trimmingCharacters(in: .whitespacesAndNewlines)

    guard isValidNid(trimmedNid), status == statusDelivered || status == statusOpened else {
      PusherLog.w("receipt skip: nid='\(trimmedNid)' status=\(status)")
      completion?()
      return
    }

    let item = PusherPending(kind: .receipt, nid: trimmedNid, status: status)

    guard PusherConfig.isReady() else {
      PusherLog.w("receipt queued: config not ready nid=\(trimmedNid)")
      PusherConfig.enqueuePending(item)
      completion?()
      return
    }

    submit(item, completion: completion)
  }

  /// Delivered / opened from a notification userInfo map when `nid` is set.
  public static func receipt(
    fromUserInfo userInfo: [AnyHashable: Any],
    status: Int,
    completion: (() -> Void)? = nil
  ) {
    let nid = extractNid(from: userInfo) ?? ""
    PusherLog.d("receipt fromUserInfo nid=\(nid) status=\(status)")
    receipt(nid: nid, status: status, completion: completion)
  }

  private static func extractNid(from userInfo: [AnyHashable: Any]) -> String? {
    if let direct = trimmed(userInfo["nid"] as? String) {
      return direct
    }

    if let data = userInfo["data"] as? [AnyHashable: Any] {
      return trimmed(data["nid"] as? String)
    }

    return nil
  }

  private static func trimmed(_ value: String?) -> String? {
    guard let value else {
      return nil
    }

    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }

  private static func submit(_ item: PusherPending, completion: (() -> Void)? = nil) {
    let shortTimeout = completion != nil
    // Persist immediately so neither delivered nor opened receipts are lost if NSE or app is suspended.
    PusherConfig.enqueuePending(item)
    let delay: TimeInterval = (item.kind == .receipt && item.status == statusDelivered)
      ? Double.random(in: 0...5.0)
      : 0
    let key = itemKey(item)
    queue.async {
      scheduledKeys.insert(key)
      let run = {
        scheduledKeys.remove(key)
        let ok = send(item, shortTimeout: shortTimeout)
        completion?()
        if ok {
          flush()
        }
      }
      if delay > 0 {
        queue.asyncAfter(deadline: .now() + delay, execute: run)
      } else {
        run()
      }
    }
  }

  /// Sends the queue in order. Stops at the first retryable failure.
  private static func flush() {
    let items = PusherConfig.drainPending()
    guard !items.isEmpty else { return }
    PusherLog.d("flushing \(items.count) pending")

    for item in items where !scheduledKeys.contains(itemKey(item)) {
      if !send(item) {
        return
      }
    }
  }

  /// True when the item is done (sent or rejected for good). False when queued for retry.
  private static func send(_ item: PusherPending, shortTimeout: Bool = false) -> Bool {
    var retryAfter: TimeInterval?
    do {
      try post(item, shortTimeout: shortTimeout)
      PusherConfig.removePending(item)
      attempt = 0
      return true
    } catch let error as HttpFailure {
      PusherLog.e("\(item.kind.rawValue) failed: HTTP \(error.code) \(error.body)")
      let retryable = error.code == 408 || error.code == 429 || error.code >= 500
      if !retryable {
        PusherConfig.removePending(item)
        return true
      }
      retryAfter = error.retryAfter
    } catch {
      PusherLog.e("\(item.kind.rawValue) failed: \(error)")
    }

    PusherConfig.enqueuePending(item)
    scheduleRetry(retryAfter: retryAfter)
    return false
  }

  private static func scheduleRetry(retryAfter: TimeInterval? = nil) {
    guard !retryScheduled else { return }
    retryScheduled = true
    let base: TimeInterval
    if let retryAfter {
      base = retryAfter
    } else {
      base = retryDelays[min(attempt, retryDelays.count - 1)]
      attempt += 1
    }
    let jitter = Double.random(in: 0...max(1.0, base * 0.25))
    let delay = base + jitter
    PusherLog.d("retry in \(Int(delay))s")
    queue.asyncAfter(deadline: .now() + delay) {
      retryScheduled = false
      flush()
    }
  }

  private static func post(_ item: PusherPending, shortTimeout: Bool = false) throws {
    guard let projectId = PusherConfig.projectId(), let statsKey = PusherConfig.statsKey() else {
      throw NSError(domain: "Pusher", code: -1, userInfo: [NSLocalizedDescriptionKey: "config missing"])
    }

    let clientId = PusherConfig.resolveClientId()
    guard !clientId.isEmpty else {
      throw NSError(domain: "Pusher", code: -4, userInfo: [NSLocalizedDescriptionKey: "clientId unavailable"])
    }

    var body: [String: Any] = [
      "clientId": clientId,
      "platform": "ios",
    ]

    let path: String
    if item.kind == .hello {
      let fields = PusherConfig.deviceFields()
      body["locale"] = item.locale ?? Locale.current.identifier
      body["isEmulator"] = fields.isEmulator
      body["debugMode"] = fields.debugMode
      body["appVersionCode"] = fields.appVersionCode
      body["sdkVersion"] = PusherConfig.sdkVersion
      body["osVersion"] = fields.osVersion
      body["appVersion"] = fields.appVersion
      body["brand"] = fields.brand
      body["model"] = fields.model
      if let token = item.token { body["token"] = token }
      path = "/\(projectId)/hi"
    } else {
      body["status"] = item.status
      path = "/\(projectId)/n/\(item.nid ?? "")"
    }

    let rawData = try JSONSerialization.data(withJSONObject: body, options: [])
    guard let raw = String(data: rawData, encoding: .utf8) else {
      PusherLog.w("POST \(path) skip: body encode failed")
      throw NSError(domain: "Pusher", code: -2, userInfo: [NSLocalizedDescriptionKey: "body encode failed"])
    }

    let timestamp = Int64(Date().timeIntervalSince1970)
    let signature = PusherHmac.signature(
      method: "POST",
      pathAndQuery: path,
      unixSeconds: timestamp,
      body: raw,
      key: statsKey
    )

    guard let url = URL(string: "\(PusherConfig.baseUrl())/v1\(path)") else {
      PusherLog.w("POST \(path) skip: bad url")
      throw NSError(domain: "Pusher", code: -3, userInfo: [NSLocalizedDescriptionKey: "bad url"])
    }

    PusherLog.d("POST start \(url) body=\(raw)")

    // Keep NSE notification display responsive on dead networks; pending queue retries later.
    let timeout: TimeInterval = shortTimeout ? 4 : 15
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.timeoutInterval = timeout
    request.setValue("application/json", forHTTPHeaderField: "content-type")
    request.setValue("\(timestamp)", forHTTPHeaderField: "x-timestamp")
    request.setValue(signature, forHTTPHeaderField: "x-signature")
    request.httpBody = rawData

    let semaphore = DispatchSemaphore(value: 0)
    var requestError: Error?
    var statusCode = -1
    var responseBody = ""
    var retryAfter: TimeInterval?

    let task = URLSession.shared.dataTask(with: request) { data, response, error in
      requestError = error
      if let http = response as? HTTPURLResponse {
        statusCode = http.statusCode
        retryAfter = parseRetryAfter(http.value(forHTTPHeaderField: "retry-after"))
      }
      if let data, let text = String(data: data, encoding: .utf8) {
        responseBody = text
      }
      semaphore.signal()
    }
    task.resume()

    if semaphore.wait(timeout: .now() + timeout) == .timedOut {
      task.cancel()
      throw URLError(.timedOut)
    }
    if let requestError {
      throw requestError
    }

    PusherLog.d("POST response path=\(path) http=\(statusCode) body=\(responseBody)")
    if statusCode < 200 || statusCode > 299 {
      throw HttpFailure(code: statusCode, body: responseBody, retryAfter: retryAfter)
    }

    try checkLegacyEnvelopeError(responseBody)
  }

  /// Guards against older server versions that returned HTTP 200 with `{"status":false}`.
  private static func checkLegacyEnvelopeError(_ responseBody: String) throws {
    let text = responseBody.trimmingCharacters(in: .whitespacesAndNewlines)
    guard text.hasPrefix("{"),
          let data = text.data(using: .utf8),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let status = json["status"] as? Bool,
          !status else {
      return
    }
    let message = (json["message"] as? String) ?? "Server rejected request"
    let lower = message.lowercased()
    let code: Int
    if lower.contains("too many") {
      code = 429
    } else if lower.contains("something went wrong") {
      code = 500
    } else {
      code = 400
    }
    throw HttpFailure(code: code, body: message, retryAfter: nil)
  }

  private static func parseRetryAfter(_ header: String?) -> TimeInterval? {
    guard let raw = trimmed(header), let seconds = Double(raw), seconds.isFinite else {
      return nil
    }
    return min(max(seconds, 1), 300)
  }
}
