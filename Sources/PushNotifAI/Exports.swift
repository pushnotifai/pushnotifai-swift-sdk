/// The core types (`PushEvent`, `DeviceContext`, `Transport`, …) live in
/// `PushNotifAICore` so the Notification Service Extension can link them
/// without dragging in extension-unsafe app API. Re-exporting keeps that an
/// internal packaging detail: `import PushNotifAI` still surfaces the whole
/// public API, exactly as before the split.
@_exported import PushNotifAICore
