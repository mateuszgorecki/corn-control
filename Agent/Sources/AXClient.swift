import ApplicationServices

/// The Accessibility client side of the agent as a whole.
enum AXClient {
    /// Seconds one Accessibility request may take before it counts as no answer.
    static let timeout: Float = 1

    /// Bounds every Accessibility request this process makes, to any element of any app. A timeout set
    /// on an app element covers only that element, not the windows and controls read from it, so it
    /// goes on the system-wide element, which sets the client-wide default.
    @discardableResult
    static func boundEveryRequest() -> Bool {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout) == .success
    }
}
