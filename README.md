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
.package(url: "https://github.com/pushnotifai/pushnotifai-swift-sdk", exact: "1.2.0"),
```

Add the `PushNotifAI` product to your app target. Pin exactly: the version you
build should be one you chose, not one a resolver picked.

## Use

```swift
Push.configure(
    PushConfiguration(apiKey: "<ingest key>", baseURL: URL(string: "https://...")!)
)
Push.identify(userId, signature: pushSignature) // signed by your server: see "Verify users" in the docs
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
| `$app_installed` | The first launch of a fresh install (a reinstall counts). Carries `version`, `installed_at` and `distribution`. See the note below. |
| `$app_updated` | The first launch after your app's version (`CFBundleShortVersionString`) changed. Carries `previous_version` and `version`. |
| `$app_open` | The app is opened, including the cold launch. Carries `from_background`, which is `"false"` exactly once per launch. Returning from Control Center, the app switcher, a call or a permission alert is not an open. |
| `$app_backgrounded` | The user left the app, ending the session `$app_open` started. |
| `$notification_permission_changed` | The notification permission changed, including the answer to the prompt and a change made in Settings while the app was closed. Carries `from` and `to`, each one of `notDetermined`, `denied`, `authorized`, `provisional`, `ephemeral`. |
| `$notification_delivered` | The NSE processed a push on-device (see below). |
| `$notification_tapped` / `$notification_dismissed` | The user tapped or swiped away one of our notifications. |

**Existing users are not installs.** When you ship the SDK in an update, every
existing user's first launch with it is the SDK's first launch on that device,
so it reports `$app_installed`. It also reports when the app was installed:
`installed_at`, the date iOS created the app's data container, which updates
keep, and `distribution`: `release` for an App Store, TestFlight, enterprise or
Developer ID build, `test` for one run from Xcode, an ad hoc build or the
simulator. PushNotifAI ignores an install from before your app adopted the SDK -
the arrival of the first install reported by a release build - so a flow it
triggers (for example a welcome series) does not reach your whole user base on
release day. Everyone who installs after that counts, however late they first
open the app. The limits:

- The install that marks adoption is itself not counted, even if it is new.
  It is usually one of your testers.
- Someone who installs the version before the SDK after that, and updates
  later, counts as a new install when they do. A TestFlight, enterprise or
  Developer ID build marks adoption too, so keep the gap between the first of
  those with the SDK and its release short.
- Test builds never mark adoption, so before it every install from one
  counts.
- A phone whose clock was badly wrong when the app was installed can be
  counted wrongly. That is one device, never your user base.
- If the install time cannot be read, the SDK reports no install: a missed
  welcome costs far less than one sent to everyone. On macOS outside the App
  Sandbox there is no container, so no install is reported there.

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
