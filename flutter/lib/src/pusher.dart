import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:device_helpers/device_helpers.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'package:pusher/features/inbox/models/models.dart';
import 'package:pusher/shared/models/models.dart';

/// Flutter client for the Pusher mobile SDK.
///
/// [init] writes keys to native storage, posts device hello via native HTTP,
/// and attaches foreground FCM listeners. Delivered receipts in background
/// come from native (Android C2DM receiver / iOS Notification Service Extension).
abstract final class Pusher {
  /// Log tag / prefix. Filter: `adb logcat | rg Pusher` or `-s Pusher`.
  static const logTag = 'Pusher';

  /// Default send API host for [inbox].
  static const defaultSendBaseUrl = 'https://send.pusher.tr';

  static const _channel = MethodChannel('pusher');

  static String? _clientId;
  static String? _projectId;
  static String? _statsKey;
  static String _sendBaseUrl = defaultSendBaseUrl;
  static bool _attached = false;
  static bool _initialized = false;
  static bool _channelHandlerSet = false;
  static Completer<void>? _helloReady;

  /// Non-error diagnostics. Defaults to [kDebugMode]; set via [init].
  static bool _logsEnabled = kDebugMode;

  /// True after a successful [init] in this isolate.
  static bool get isInitialized => _initialized;

  /// Completes once the initial `/hi` request has finished and canonical
  /// `clientId` is synced.
  static Future<void> get ready => _waitHelloReady();

  /// Stable client install id from native storage.
  static String? get clientId => _clientId;

  static Future<void> _waitHelloReady() async {
    final completer = _helloReady;
    if (completer != null && !completer.isCompleted) {
      await completer.future.timeout(
        const Duration(seconds: 15),
        onTimeout: () {},
      );
    }
  }

  static void _ensureChannelHandler() {
    if (_channelHandlerSet) {
      return;
    }
    _channelHandlerSet = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'onHelloReady') {
        final resolved = (call.arguments as String?)?.trim().toLowerCase();
        if (resolved != null && resolved.isNotEmpty) {
          _clientId = resolved;
          _log('onHelloReady clientId=$_clientId');
        }
        final completer = _helloReady;
        if (completer != null && !completer.isCompleted) {
          completer.complete();
        }
      }
    });
  }

  /// Retrieves the stable client id from native storage after `/hi` completes.
  static Future<String?> getClientId() async {
    await _waitHelloReady();

    if (_clientId != null) {
      return _clientId;
    }

    if (_platform() == null) {
      return null;
    }

    try {
      final id = await _channel.invokeMethod<String>('clientId');
      return _clientId = id?.toLowerCase();
    } on Object catch (error) {
      _logError('getClientId error: $error');
      return null;
    }
  }

  /// Loads keys into native, posts hello, attaches foreground listeners.
  ///
  /// Host only passes [projectId] and [statsKey]. iOS App Group
  /// (`group.<mainBundleId>`) is fixed by the plugin — see README for NSE
  /// setup.
  ///
  /// [enableLogs] defaults to [kDebugMode]. Pass `false` to silence
  /// non-error logs even in debug. Errors always log.
  ///
  /// [sendBaseUrl] overrides the host used by [inbox]
  /// (default [defaultSendBaseUrl]).
  static Future<void> init({
    required String projectId,
    required String statsKey,
    bool? enableLogs,
    String? sendBaseUrl,
  }) async {
    _logsEnabled = enableLogs ?? kDebugMode;

    final pid = projectId.trim();
    final key = statsKey.trim();

    if (pid.isEmpty) {
      throw ArgumentError.value(projectId, 'projectId', 'required');
    }

    if (key.isEmpty) {
      throw ArgumentError.value(statsKey, 'statsKey', 'required');
    }

    final sendUrl = (sendBaseUrl ?? defaultSendBaseUrl).trim().replaceAll(
      RegExp(r'/+$'),
      '',
    );
    if (sendUrl.isEmpty) {
      throw ArgumentError.value(sendBaseUrl, 'sendBaseUrl', 'required');
    }

    _projectId = pid;
    _statsKey = key;
    _sendBaseUrl = sendUrl;

    if (_platform() == null) {
      _log('init skip: unsupported platform');
      return;
    }

    _log('init start projectId=$pid');

    _ensureChannelHandler();
    _helloReady = Completer<void>();

    final args = await _helloArgs(projectId: pid, statsKey: key);
    args['enableLogs'] = _logsEnabled;

    final id = await _channel.invokeMethod<String>('init', args);
    _clientId ??= id?.toLowerCase();
    _initialized = true;
    _log('init ok clientId=$_clientId');
    attach();
  }

  /// This install's receipt inbox (last 7 days).
  ///
  /// Calls `GET send.pusher.tr/v1/<projectId>/notifications/inbox/<clientId>`
  /// with the same HMAC scheme as stats (`x-timestamp` / `x-signature`).
  static Future<List<InboxItem>> inbox() async {
    final projectId = _projectId;
    final statsKey = _statsKey;
    if (projectId == null || statsKey == null) {
      throw StateError('Call Pusher.init before inbox');
    }

    final id = await getClientId();
    if (id == null || id.isEmpty) {
      throw StateError('clientId unavailable');
    }

    final pathAndQuery =
        '/$projectId/notifications/inbox/${Uri.encodeComponent(id)}';
    final unix = DateTime.now().toUtc().millisecondsSinceEpoch ~/ 1000;
    final canonical = ['GET', pathAndQuery, '$unix', ''].join('\n');
    final digest = Hmac(
      sha256,
      utf8.encode(statsKey),
    ).convert(utf8.encode(canonical));
    final signature = base64Encode(digest.bytes);

    final uri = Uri.parse('$_sendBaseUrl/v1$pathAndQuery');
    _log('inbox request GET $uri');
    const timeout = Duration(seconds: 15);
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final request = await client.getUrl(uri).timeout(timeout);
      request.headers.set('x-timestamp', '$unix');
      request.headers.set('x-signature', signature);
      final response = await request.close().timeout(timeout);
      final body = await response
          .transform(utf8.decoder)
          .join()
          .timeout(timeout);
      _log('inbox response ${response.statusCode} $body');
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw HttpException(
          'inbox HTTP ${response.statusCode}: $body',
          uri: uri,
        );
      }

      final decoded = jsonDecode(body);
      if (decoded is! Map) {
        throw const FormatException('inbox: expected object');
      }
      if (decoded['status'] != true) {
        throw StateError('inbox failed: ${decoded['message'] ?? body}');
      }
      final rows = _inboxRows(decoded['data']);
      return [
        for (final item in rows)
          if (item is Map)
            InboxItem.fromJson(Map<String, dynamic>.from(item)),
      ];
    } finally {
      client.close(force: true);
    }
  }

  /// Accepts either a bare list or a `{items: [...]}` page envelope.
  static List<dynamic> _inboxRows(Object? data) {
    if (data is List) {
      return data;
    }
    if (data is Map) {
      final items = data['items'];
      if (items is List) {
        return items;
      }
    }
    return const [];
  }

  /// Foreground delivered + notification-open listeners.
  ///
  /// Called from [init]. Safe to call again; no-op if already attached.
  static void attach() {
    if (!_initialized) {
      throw StateError('Call Pusher.init before attach');
    }

    if (_attached) {
      _log('attach skip: already attached');
      return;
    }

    _attached = true;
    _log('attach listeners');

    if (!Platform.isAndroid) {
      FirebaseMessaging.onMessage.listen((message) {
        _log('onMessage data=${message.data}');
        unawaited(_receiptFromMessage(message, .delivered));
      });
    }

    FirebaseMessaging.onMessageOpenedApp.listen((message) {
      _log('onMessageOpenedApp data=${message.data}');
      unawaited(_receiptFromMessage(message, .opened));
    });

    FirebaseMessaging.instance.onTokenRefresh.listen((token) {
      _log('onTokenRefresh');
      unawaited(syncToken(token: token));
    });

    unawaited(_openFromTerminated());
  }

  /// Opened from a cold start (tap while terminated).
  static Future<void> _openFromTerminated() async {
    final initial = await FirebaseMessaging.instance.getInitialMessage();

    if (initial != null) {
      _log('getInitialMessage data=${initial.data}');
      await _receiptFromMessage(initial, .opened);
    } else {
      _log('getInitialMessage null');
    }
  }

  /// Optional Dart fallback for delivered receipts.
  ///
  /// Prefer native Android receiver / iOS NSE. Kept for hosts that still
  /// register `FirebaseMessaging.onBackgroundMessage`.
  static Future<void> onBackgroundMessage(RemoteMessage message) async {
    _log('onBackgroundMessage data=${message.data}');
    await _receiptFromMessage(message, .delivered);
  }

  /// Posts device hello via native HTTP.
  static Future<void> hello({String? token}) async {
    if (_platform() == null) {
      _log('hello skip: unsupported platform');
      return;
    }

    await _waitHelloReady();

    final args = await _helloArgs(token: token);
    _log('hello invoke token=${args['token'] != null}');
    await _channel.invokeMethod<void>('hello', args);
  }

  /// Upserts the FCM token on the stats device row (via [hello]).
  static Future<void> syncToken({String? token}) async {
    final trimmed = token?.trim();
    final value = (trimmed != null && trimmed.isNotEmpty)
        ? trimmed
        : await _fcmToken();

    if (value == null || value.isEmpty) {
      _log('syncToken skip: empty token');
      return;
    }

    _log('syncToken');
    await hello(token: value);
  }

  /// Posts one receipt via native HTTP.
  ///
  /// Hosts that show a local notification (e.g. Android foreground) should call
  /// this on tap: `unawaited(Pusher.receipt(nid: nid, status: .opened));`.
  static Future<void> receipt({
    required String nid,
    required PusherNotificationStatus status,
  }) async {
    final trimmed = nid.trim();

    if (trimmed.isEmpty) {
      _log('receipt skip: empty nid');
      return;
    }

    if (_platform() == null) {
      _log('receipt skip: unsupported platform');
      return;
    }

    await _waitHelloReady();

    _log('receipt invoke nid=$trimmed status=${status.id}');
    await _channel.invokeMethod<void>('receipt', {
      'nid': trimmed,
      'status': status.id,
    });
  }

  /// Delivered / opened from an FCM [message] when `data.nid` is present.
  static Future<void> _receiptFromMessage(
    RemoteMessage message,
    PusherNotificationStatus status,
  ) async {
    try {
      final nid = message.data['nid']?.toString().trim();

      if (nid == null || nid.isEmpty) {
        _log('receiptFromMessage skip: no nid keys=${message.data.keys}');
        return;
      }

      await receipt(nid: nid, status: status);
    } on Object catch (error) {
      _logError('receiptFromMessage error: $error');
    }
  }

  /// Builds hello/init args. Device fields are omitted when unavailable;
  /// native skips hello in that case but still stores config.
  static Future<Map<String, Object?>> _helloArgs({
    String? projectId,
    String? statsKey,
    String? token,
  }) async {
    final device = await _deviceInfo();
    final resolvedToken = token ?? await _fcmToken();

    _log(
      'helloArgs device=${device != null} '
      'token=${resolvedToken != null} '
      'appVersionCode=${device?.appVersionCode}',
    );

    return {
      'projectId': ?projectId,
      'statsKey': ?statsKey,
      'locale': Platform.localeName,
      'isEmulator': ?device?.isEmulator,
      'debugMode': ?device?.debugMode,
      'appVersionCode': ?device?.appVersionCode,
      'token': ?resolvedToken,
      'osVersion': ?device?.osVersion,
      'appVersion': ?device?.appVersion,
      'brand': ?device?.brand,
      'model': ?device?.model,
      'client': ?device?.client,
    };
  }

  /// Required hello fields from [DeviceHelpers], or null on failure.
  static Future<
    ({
      bool isEmulator,
      bool debugMode,
      String appVersionCode,
      String osVersion,
      String appVersion,
      String brand,
      String model,
      String? client,
    })?
  >
  _deviceInfo() async {
    try {
      final info = await DeviceHelpers.getInfo();
      final appVersionCode = info.appBuild.trim();
      final osVersion = info.osVersion.trim();
      final appVersion = info.appVersion.trim();
      final brand = info.brand.trim();
      final model = info.model.trim();
      final rawUuid = info.uuid.trim();
      final client = rawUuid.isNotEmpty && rawUuid.toLowerCase() != 'n/a'
          ? rawUuid
          : null;

      if (appVersionCode.isEmpty ||
          osVersion.isEmpty ||
          appVersion.isEmpty ||
          brand.isEmpty ||
          model.isEmpty) {
        _log('deviceInfo skip: missing required device fields');
        return null;
      }

      return (
        isEmulator: info.isEmulator,
        debugMode: kDebugMode || info.isDebugMode,
        appVersionCode: appVersionCode,
        osVersion: osVersion,
        appVersion: appVersion,
        brand: brand,
        model: model,
        client: client,
      );
    } on Object catch (error) {
      _logError('deviceInfo error: $error');
      return null;
    }
  }

  /// Current FCM token, or null.
  static Future<String?> _fcmToken() async {
    try {
      if (!await FirebaseMessaging.instance.isSupported()) {
        _log('fcmToken skip: unsupported');
        return null;
      }

      final token = await FirebaseMessaging.instance.getToken();

      if (token == null || token.trim().isEmpty) {
        _log('fcmToken skip: empty');
        return null;
      }

      return token.trim();
    } on Object catch (error) {
      _logError('fcmToken error: $error');
      return null;
    }
  }

  /// `android` / `ios`. Null skips the request on other hosts.
  static String? _platform() {
    if (Platform.isAndroid) {
      return 'android';
    }

    if (Platform.isIOS) {
      return 'ios';
    }

    return null;
  }

  /// Diagnostic log. No-op unless [_logsEnabled].
  static void _log(String message) {
    if (!_logsEnabled) {
      return;
    }

    debugPrint('$logTag $message');
  }

  /// Error log. Always prints.
  static void _logError(String message) {
    debugPrint('$logTag $message');
  }
}
