package tr.pusher.sdk

import android.content.Context
import org.json.JSONObject
import java.io.BufferedReader
import java.io.IOException
import java.io.InputStreamReader
import java.io.OutputStreamWriter
import java.net.HttpURLConnection
import java.net.URL
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.ThreadLocalRandom
import java.util.concurrent.TimeUnit

/// Native signed HTTP client for hello and notification receipts.
///
/// A request that fails on the network, with 408, 429 or 5xx, is saved to a disk
/// queue and retried with jittered backoff for up to 48 hours. Other 4xx answers are final.
object PusherClient {
  const val STATUS_DELIVERED = 1
  const val STATUS_OPENED = 2

  private val nidPattern = Regex("^[A-Za-z0-9_-]{1,128}$")
  private val retryDelaysSeconds = longArrayOf(30, 120, 600, 1800, 3600)

  private class HttpFailure(
    val code: Int,
    message: String,
    val retryAfterSeconds: Long? = null,
  ) : IOException(message)

  private val executor = Executors.newSingleThreadScheduledExecutor()
  private val scheduledKeys = ConcurrentHashMap.newKeySet<String>()

  /// Touched only on [executor].
  private var attempt = 0
  private var retryScheduled = false

  private fun itemKey(item: PusherPending): String =
    if (item.kind == PusherPending.KIND_HELLO) "hello" else "r:${item.nid}:${item.status}"

  /// Posts device hello. Optional fields come from Flutter [device_helpers].
  fun hello(
    context: Context,
    token: String? = null,
    locale: String? = null,
    isEmulator: Boolean? = null,
    debugMode: Boolean? = null,
    appVersionCode: String? = null,
    osVersion: String? = null,
    appVersion: String? = null,
    brand: String? = null,
    model: String? = null,
  ) {
    if (!PusherConfig.isReady(context)) {
      PusherLog.w("hello skip: config not ready")
      return
    }

    if (isEmulator != null &&
      debugMode != null &&
      !appVersionCode.isNullOrBlank() &&
      !osVersion.isNullOrBlank() &&
      !appVersion.isNullOrBlank() &&
      !brand.isNullOrBlank() &&
      !model.isNullOrBlank()
    ) {
      PusherConfig.saveDeviceFields(
        context,
        PusherDeviceFields(
          isEmulator = isEmulator,
          debugMode = debugMode,
          appVersionCode = appVersionCode.trim(),
          osVersion = osVersion.trim(),
          appVersion = appVersion.trim(),
          brand = brand.trim(),
          model = model.trim(),
        ),
      )
    }

    val item = PusherPending(
      kind = PusherPending.KIND_HELLO,
      token = token?.trim()?.takeIf { it.isNotEmpty() },
      locale = locale?.trim()?.takeIf { it.isNotEmpty() },
    )
    submit(context, item)
  }

  /// Sends everything waiting in the retry queue.
  fun flushPending(context: Context) {
    val app = context.applicationContext
    executor.execute { flush(app) }
  }

  /// Posts one receipt when [nid] is valid. [onDone] always fires once.
  fun receipt(context: Context, nid: String, status: Int, onDone: (() -> Unit)? = null) {
    val trimmed = nid.trim()

    if (!nidPattern.matches(trimmed) || (status != STATUS_DELIVERED && status != STATUS_OPENED)) {
      PusherLog.w("receipt skip: nid='$trimmed' status=$status")
      onDone?.invoke()
      return
    }

    val item = PusherPending(PusherPending.KIND_RECEIPT, nid = trimmed, status = status)

    if (!PusherConfig.isReady(context)) {
      PusherLog.w("receipt queued: config not ready nid=$trimmed")
      PusherConfig.enqueuePending(context, item)
      onDone?.invoke()
      return
    }

    submit(context, item, onDone)
  }

  /// Delivered receipt from FCM data map when `nid` is set.
  fun receiptFromData(
    context: Context,
    data: Map<String, String>,
    status: Int,
    onDone: (() -> Unit)? = null,
  ) {
    val nid = data["nid"].orEmpty()
    PusherLog.d("receiptFromData nid=$nid status=$status keys=${data.keys}")
    receipt(context, nid, status, onDone)
  }

  private fun submit(context: Context, item: PusherPending, onDone: (() -> Unit)? = null) {
    val app = context.applicationContext
    val shortTimeout = onDone != null
    // Persist immediately so neither delivered nor opened receipts are lost if the OS kills the process.
    PusherConfig.enqueuePending(app, item)
    val delayMs = if (item.kind == PusherPending.KIND_RECEIPT && item.status == STATUS_DELIVERED) {
      // Spread delivered receipts within Android's 10s BroadcastReceiver.goAsync ANR window.
      val maxJitter = if (shortTimeout) 2_501L else 7_001L
      ThreadLocalRandom.current().nextLong(0, maxJitter)
    } else {
      0L
    }
    val key = itemKey(item)
    scheduledKeys.add(key)
    executor.schedule({
      scheduledKeys.remove(key)
      val ok = try {
        send(app, item, shortTimeout)
      } finally {
        onDone?.invoke()
      }
      if (ok) {
        flush(app)
      }
    }, delayMs, TimeUnit.MILLISECONDS)
  }

  /// Sends the queue in order. Stops at the first retryable failure.
  private fun flush(app: Context) {
    val items = PusherConfig.drainPending(app)
    if (items.isEmpty()) return
    PusherLog.d("flushing ${items.size} pending")

    for (item in items) {
      if (scheduledKeys.contains(itemKey(item))) continue
      if (!send(app, item)) {
        return
      }
    }
  }

  /// True when the item is done (sent or rejected for good). False when queued for retry.
  private fun send(app: Context, item: PusherPending, shortTimeout: Boolean = false): Boolean {
    var retryAfter: Long? = null
    try {
      post(app, item, shortTimeout)
      PusherConfig.removePending(app, item)
      attempt = 0
      return true
    } catch (error: HttpFailure) {
      val retryable = error.code == 408 || error.code == 429 || error.code >= 500
      PusherLog.e("${item.kind} failed: ${error.message}", error)
      if (!retryable) {
        PusherConfig.removePending(app, item)
        return true
      }
      retryAfter = error.retryAfterSeconds
    } catch (error: Exception) {
      PusherLog.e("${item.kind} failed: ${error.message}", error)
    }

    PusherConfig.enqueuePending(app, item)
    scheduleRetry(app, retryAfter)
    return false
  }

  private fun scheduleRetry(app: Context, retryAfterSeconds: Long? = null) {
    if (retryScheduled) return
    retryScheduled = true
    val base = retryAfterSeconds ?: retryDelaysSeconds[minOf(attempt, retryDelaysSeconds.lastIndex)]
    if (retryAfterSeconds == null) {
      attempt++
    }
    val jitterRange = (base / 4L).coerceAtLeast(1L)
    val delay = base + ThreadLocalRandom.current().nextLong(0, jitterRange + 1L)
    PusherLog.d("retry in ${delay}s")
    executor.schedule({
      retryScheduled = false
      flush(app)
    }, delay, TimeUnit.SECONDS)
  }

  private fun post(context: Context, item: PusherPending, shortTimeout: Boolean = false) {
    val projectId = PusherConfig.projectId(context)
      ?: throw IllegalStateException("projectId is null")
    val statsKey = PusherConfig.statsKey(context)
      ?: throw IllegalStateException("statsKey is null")

    val clientId = PusherConfig.resolveClientId(context)
    val body = JSONObject()
      .put("clientId", clientId)
      .put("platform", "android")

    val path = if (item.kind == PusherPending.KIND_HELLO) {
      val fields = PusherConfig.deviceFields(context)
      body
        .put("locale", item.locale ?: Locale.getDefault().toString())
        .put("isEmulator", fields.isEmulator)
        .put("debugMode", fields.debugMode)
        .put("appVersionCode", fields.appVersionCode)
        .put("sdkVersion", PusherConfig.SDK_VERSION)
        .put("osVersion", fields.osVersion)
        .put("appVersion", fields.appVersion)
        .put("brand", fields.brand)
        .put("model", fields.model)
      item.token?.let { body.put("token", it) }
      "/$projectId/hi"
    } else {
      body.put("status", item.status)
      "/$projectId/n/${item.nid}"
    }

    val raw = body.toString()
    val timestamp = System.currentTimeMillis() / 1000L
    val signature = PusherHmac.signature(
      method = "POST",
      pathAndQuery = path,
      unixSeconds = timestamp,
      body = raw,
      key = statsKey,
    )

    val url = URL("${PusherConfig.baseUrl()}/v1$path")
    PusherLog.d("POST start $url body=$raw")

    val timeoutMs = if (shortTimeout) 2_500 else 15_000
    val connection = (url.openConnection() as HttpURLConnection).apply {
      requestMethod = "POST"
      connectTimeout = timeoutMs
      readTimeout = timeoutMs
      doOutput = true
      setRequestProperty("content-type", "application/json")
      setRequestProperty("x-timestamp", timestamp.toString())
      setRequestProperty("x-signature", signature)
    }

    try {
      OutputStreamWriter(connection.outputStream, Charsets.UTF_8).use { it.write(raw) }

      val code = connection.responseCode
      val responseBody = readBody(connection, code)
      val retryAfter = parseRetryAfter(connection.getHeaderField("retry-after"))
      PusherLog.d("POST response path=$path http=$code body=$responseBody")
      if (code !in 200..299) {
        throw HttpFailure(code, "HTTP $code: $responseBody", retryAfter)
      }
      checkLegacyEnvelopeError(responseBody)
    } finally {
      connection.disconnect()
    }
  }

  /// Guards against older server versions that returned HTTP 200 with `{"status":false}`.
  private fun checkLegacyEnvelopeError(responseBody: String) {
    val trimmed = responseBody.trim()
    if (!trimmed.startsWith("{")) return
    val json = try {
      JSONObject(trimmed)
    } catch (_: Exception) {
      return
    }
    if (json.has("status") && !json.optBoolean("status", true)) {
      val message = json.optString("message", "Server rejected request")
      val lower = message.lowercase()
      val code = when {
        "too many" in lower -> 429
        "something went wrong" in lower -> 500
        else -> 400
      }
      throw HttpFailure(code, "API error: $message")
    }
  }

  private fun parseRetryAfter(header: String?): Long? {
    val seconds = header?.trim()?.toLongOrNull() ?: return null
    return seconds.coerceIn(1L, 300L)
  }

  private fun readBody(connection: HttpURLConnection, code: Int): String {
    val stream = if (code >= 400) connection.errorStream else connection.inputStream
    return stream?.let {
      BufferedReader(InputStreamReader(it, Charsets.UTF_8)).use { reader -> reader.readText() }
    }.orEmpty()
  }
}
