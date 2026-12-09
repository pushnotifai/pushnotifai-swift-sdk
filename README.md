# PushNotifAI Swift SDK

Streams your app's analytics events to PushNotifAI and reports what happened to
every push it sends back: **delivered**, **opened**, **dismissed**. Delivery is
real delivery, measured on the device by a Notification Service Extension, not
"APNs accepted the request".

Swift 6, iOS 16+ / macOS 13+, no third-party dependencies.

> This repository is published from PushNotifAI's main repository on every
> release, so pull requests here are not merged directly. Issues are welcome.

## Install

```swift
.package(url: "https://github.com/pushnotifai/pushnotifai-swift-sdk", exact: "1.0.1"),
```

Add the `PushNotifAI` product to your app target. Pin exactly: the version you
build should be one you chose, not one a resolver picked.

## Use

```swift
Push.configure(
    PushConfiguration(apiKey: "<ingest key>", baseURL: URL(string: "https://...")!)
)
Push.identify(userId)
Push.track("lesson_completed", properties: ["case_id": caseId])
```

That is the whole app-side integration. By default the SDK swizzles the system
callbacks the way OneSignal and Firebase do, so APNs token registration and
tap/dismiss reporting need no app code at all. Set `swizzlingEnabled: false` to
wire it by hand.

## What the SDK reports on its own

Reserved names, `$`-prefixed so they cannot collide with your own events, and
marked `autocapture` on the server so a report can tell our instrumentation
from yours:

| Event | When |
|---|---|
| `$app_installed` | The first launch of a fresh install (a reinstall counts). Carries `version`. See the note below. |
| `$app_updated` | The first launch after your app's version (`CFBundleShortVersionString`) changed. Carries `previous_version` and `version`. |
| `$app_open` | The app is opened, including the cold launch. Carries `from_background`, which is `"false"` exactly once per launch. Returning from Control Center, the app switcher, a call or a permission alert is not an open. |
| `$app_backgrounded` | The user left the app, ending the session `$app_open` started. |
| `$notification_permission_changed` | The notification permission changed, including the answer to the prompt and a change made in Settings while the app was closed. Carries `from` and `to`, each one of `notDetermined`, `denied`, `authorized`, `provisional`, `ephemeral`. |
| `$notification_delivered` | The NSE processed a push on-device (see below). |
| `$notification_tapped` / `$notification_dismissed` | The user tapped or swiped away one of our notifications. |

**Existing users count as installs once.** The SDK has no record of a device
before its first launch with the SDK, so when you ship it in an update, every
existing user reports `$app_installed` on their first launch of that update.
Guard any flow triggered by `$app_installed` (for example a welcome series) so
it does not fire at your whole user base on release day.

The app lifecycle events are here so retention means the same thing in every
app and does not change when you rework your own event names. Set
`capturesAppLifecycleEvents: false` if you already track your own versions of
the four `$app_*` events and would rather not have both. Permission changes
and the notification events are reported either way.

`$notification_permission_changed` is only noticed when the SDK reads the
permission: on every return to the app with swizzling on (the default), or
whenever you call `updateNotifPermissionStatus` yourself.

The ingest key is write-only by design: it authorises `POST /v1/events` and
`/v1/identify` and nothing else, so shipping it in a binary is safe.

## Delivered telemetry (the Notification Service Extension)

Add an NSE target to your app whose principal class subclasses ours:

```swift
import PushNotifAINSE

final class NotificationService: PushNotifAIServiceExtension {}
```

Then share an app group between the app and the extension named
`group.<your-app-bundle-id>.pushnotifai`. Both processes derive that id from
their own bundle id, so following the convention means neither target needs any
configuration. A different id goes in the extension's `PushNotifAIAppGroup`
Info.plist key.

**The app group is load-bearing and fails silently without it.** With no group,
the extension has no config to beacon with, passes the notification through
untouched, and `delivered` is simply never reported - which looks exactly like
a working integration until you notice the column is empty. Create the group in
the Apple Developer portal, enable it on *both* App IDs, and regenerate any
distribution provisioning profiles, since profiles are capability-scoped.

Full walkthrough, including an existing extension that already handles other
pushes: [`NSE-SETUP.md`](NSE-SETUP.md).

## Layout

| Target | Links into | Contains |
|---|---|---|
| `PushNotifAICore` | app and extension | wire types, telemetry payloads, app-group config and spool |
| `PushNotifAI` | app only | client, buffering, swizzling, lifecycle |
| `PushNotifAINSE` | extension only | the drop-in `UNNotificationServiceExtension` base class |

The split is deliberate: `PushNotifAI` touches `UIApplication`, which must never
link into an extension binary. An extension depends on `PushNotifAINSE` and
`PushNotifAICore`, never on `PushNotifAI`.

## License

MIT. See [`LICENSE`](LICENSE).
