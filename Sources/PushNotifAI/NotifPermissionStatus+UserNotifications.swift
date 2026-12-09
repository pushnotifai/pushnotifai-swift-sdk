#if canImport(UserNotifications)
    import PushNotifAICore
    import UserNotifications

    /// Translating the OS value into the one the server accepts.
    ///
    /// Public, and deliberately not tucked inside `SystemHooks`. An app that
    /// sets `swizzlingEnabled: false` gets no hooks and has to report the
    /// permission itself; without this it would be hand-rolling the server's
    /// exact spelling from a doc comment, and a near miss is dropped silently
    /// rather than stored wrong - which is the worst kind of wrong to debug.
    extension NotifPermissionStatus {
        /// `nil` for a state this SDK does not know.
        ///
        /// Not a guess: a sixth state added by a future iOS is not `denied`,
        /// and reporting it as one would put users in the opt-out numbers who
        /// never opted out. Nil means unknown, which is exactly what the
        /// server already does with an absent field.
        public init?(_ status: UNAuthorizationStatus) {
            switch status {
            case .notDetermined: self = .notDetermined
            case .denied: self = .denied
            case .authorized: self = .authorized
            case .provisional: self = .provisional
            case .ephemeral: self = .ephemeral
            @unknown default: return nil
            }
        }
    }
#endif
