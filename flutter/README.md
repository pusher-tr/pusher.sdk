# pusher

Pusher mobile SDK for Flutter: device hello and notification receipts.

Flutter supplies **project id** and **stats key**. Native Android/iOS own
HMAC signing and HTTP (`hello` / receipts). `device_helpers` stays a Dart
dependency for OS/app fields on hello.

Supports CocoaPods (`flutter/ios/pusher.podspec`) and **Swift Package Manager**
(`ios/Package.swift` for native/NSE `PusherCore`).

Dart entrypoint: `import 'package:pusher/pusher.dart'`.

## Install

```yaml
dependencies:
  pusher:
    git:
      url: https://github.com/pusher-tr/sdk.git
      path: flutter
```

No manual `Podfile` entry is needed for the main `Runner` target — `flutter pub get`
is enough. Requires Firebase Messaging in the host (`Firebase.initializeApp` before use).

Android package: `tr.pusher.sdk`.

## Keys

| Arg | What |
| --- | --- |
| `projectId` | Project public key from panel Settings (not Mongo `_id`) |
| `statsKey` | Per-project stats key from the panel |

## Quick start

```dart
import 'package:pusher/pusher.dart';

await Pusher.init(
  projectId: 'YOUR_PROJECT_ID',
  statsKey: 'YOUR_STATS_KEY',
  // enableLogs: false, // optional; defaults to kDebugMode
);
```

`init` writes config to native storage, posts device hello on a native thread,
and attaches foreground FCM listeners (opened / foreground delivered via
MethodChannel → native HTTP).

Hosts that show a local notification (Android foreground) should report open
themselves when the user taps it:

```dart
unawaited(Pusher.receipt(nid: nid, status: .opened));
```

## Background delivered

| Platform | How |
| --- | --- |
| Android | Plugin `PusherMessagingReceiver` (C2DM) — no Dart handler required |
| iOS | Host Notification Service Extension calls `PusherCore.handleNotification` |

### iOS App Group + NSE (optional)

Only needed if you want **background `delivered`** receipts while the iOS app is
closed. Without an NSE, the main app still reports `opened` and foreground
`delivered` receipts with zero `Podfile` changes.

The plugin always uses App Group id:

```text
group.<mainBundleId>
```

Example: host bundle `com.example.app` → `group.com.example.app`.

Create that App Group and enable it on **both** `Runner` and the Notification
Service Extension entitlements. Do not invent a different group name.

Then:

1. Add **`PusherCore`** **only** to the NSE target (it has no `Flutter.framework`
   dependency and does not collide with Runner’s `pusher.framework`).
2. Push payload must include `mutable-content: 1` and `data.nid`.

```ruby
# ios/Podfile — Notification Service Extension target ONLY (not Runner)
pod 'PusherCore', :path => File.join('.symlinks', 'plugins', 'pusher', 'ios')
```

```swift
import PusherCore

// inside didReceive(_:withContentHandler:)
PusherCore.handleNotification(request.content.userInfo) {
  contentHandler(bestAttemptContent)
}
```

## Methods

| Method | Role |
| --- | --- |
| `init` | Native config + hello + attach |
| `clientId` / `getClientId` | Stable install/client id |
| `syncToken` | Hello with FCM token |
| `hello` / `receipt` / `attach` | Public if needed alone |
| `inbox` | This install’s receipt inbox (HMAC → send) |
| `onBackgroundMessage` | Optional Dart fallback only |

```dart
final clientId = await Pusher.getClientId();
unawaited(Pusher.syncToken(token: token));
final List<InboxItem> inbox = await Pusher.inbox();
```

## Device Payloads

Sample JSON payloads collected from the client and sent to `stats.pusher.tr`:

### 1. Device Registration (`POST /<pid>/hi`)

```json
{
  "clientId": "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
  "platform": "ios",
  "locale": "tr_TR",
  "isEmulator": false,
  "debugMode": false,
  "appVersionCode": "100",
  "sdkVersion": "1.0.0",
  "token": "fcm_token_optional",
  "osVersion": "18.0",
  "appVersion": "1.0.0",
  "brand": "Apple",
  "model": "iPhone 15 Pro"
}
```

### 2. Notification Receipt (`POST /<pid>/n/<nid>`)

```json
{
  "clientId": "a1b2c3d4-e5f6-7890-abcd-ef1234567890",
  "platform": "ios",
  "status": 1
}
```
*`status`: `1` = delivered, `2` = opened.*

## Signing

HMAC-SHA256 over:

```text
METHOD
path+query
unixSeconds
body
```

Headers: `x-timestamp`, `x-signature`. Sign path **without** `/v1`.
