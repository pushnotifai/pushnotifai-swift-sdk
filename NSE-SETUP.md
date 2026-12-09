# Delivered telemetry: Notification Service Extension setup

APNs only ever confirms it *accepted* a push. The Notification Service
Extension (NSE) runs on-device when the payload arrives - the only moment
"delivered" is actually knowable - and beacons it back to PushNotifAI,
closing the funnel: sent -> accepted -> delivered -> opened/dismissed.

Without this setup everything else still works; you just never see
`delivered`, and opened counts may exceed delivered counts on the dashboard.

## What you add to your app

### 1. Create the extension target

In Xcode: File > New > Target > **Notification Service Extension**. Name it
anything (e.g. `NotificationService`). Delete the template body and subclass
the SDK instead:

```swift
import PushNotifAINSE

final class NotificationService: PushNotifAIServiceExtension {}
```

Add the `PushNotifAINSE` library product to the extension target only. It
deliberately excludes the main SDK, which uses app-only API an extension may
not link.

### 2. Create an app group

Both targets need the same app group so the extension can read the SDK's
config and park beacons the network attempt could not deliver:

- Add the **App Groups** capability to the app target *and* the extension
  target, with the group id **`group.<your-app-bundle-id>.pushnotifai`**
  (e.g. `group.com.yourcompany.yourapp.pushnotifai` for
  `com.yourcompany.yourapp`).
- This changes both provisioning profiles.

That naming is the SDK's convention, and following it means **you are done** -
the app and the extension each derive the group from their own bundle id and
find each other automatically.

Only if your group id cannot follow the convention, point both sides at it
explicitly. App side, in your existing configuration:

```swift
Push.configure(PushConfiguration(
    apiKey: ...,
    baseURL: ...,
    appGroupId: "group.custom-id"
))
```

Extension side, an Info.plist entry on the extension target:

```
PushNotifAIAppGroup = group.custom-id
```

(or override `appGroupId` in your subclass if you prefer code.)

That's it. Everything else - token registration, tap and dismissal
reporting, category registration - happens automatically when you configure
the SDK.

## What "automatically" means (and how to opt out)

Like OneSignal, Firebase, and Braze, the SDK swizzles the system callbacks at
configure time (`swizzlingEnabled` in `PushConfiguration`, on by default):

- **APNs tokens**: your `UIApplicationDelegate`'s token callback is hooked;
  the token is registered with the topic (your bundle id) and the APNs
  environment (read from the embedded provisioning profile - App Store
  builds have none, which itself means production). The SDK also re-registers
  with APNs on every launch once permission exists, so tokens never go stale.
  Asking the *user* for permission stays your job - that moment is a product
  decision.
- **Taps and dismissals**: your `UNUserNotificationCenterDelegate`'s
  `didReceive` is hooked (or a delegate is provided if you never set one).
  Every wrapper always forwards to your original implementation - your
  deep-link routing is untouched - and PushNotifAI sends report
  `$notification_tapped` / `$notification_dismissed` with their `send_id`.
- **Dismissal category**: iOS only reports swipe-to-dismiss for categories
  registered with `.customDismissAction`. The SDK registers its category at
  configure time - a *union* with your existing categories, never a replace -
  and the NSE re-registers it as each push arrives, so even an app that
  later replaces the category set keeps dismissal reporting.

To integrate manually instead, set `swizzlingEnabled: false` and call
`PushClient.registerPushToken` from your token callback and
`Push.handleNotificationResponse(response)` from `didReceive`
(it returns whether the notification was a PushNotifAI send and never touches
the completion handler). Apps that manage their whole category set should
also set `automaticallyRegistersNotificationCategory: false` and include
`Push.notificationCategory` in their own `setNotificationCategories` call.

## How the beacon behaves

- **Durability first.** The delivered event is written to an on-disk spool in
  the app group *before* any network attempt. If the system time-limits the
  extension, the main app uploads the spooled beacon on its next launch.
- **Display is never blocked on the network.** The upload attempt uses a 5s
  timeout (override `beaconTimeout` to tune); the notification is handed back
  to the system as soon as it finishes either way. A few seconds of maximum
  hold-back is the standard tradeoff for delivery telemetry.
- **Fails closed.** No app group, no shared config, or a non-PushNotifAI
  push: the extension passes the notification through untouched and records
  nothing.
- **Idempotent.** Beacons carry stable event ids; the server dedupes, so the
  extension's upload racing the app's spool drain can never double-count.
