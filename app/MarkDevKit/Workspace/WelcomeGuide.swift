//
//  WelcomeGuide.swift
//  MarkDevKit
//
//  Bundled welcome note loader and one-time first-launch onboarding policy.
//

import Foundation

/// Locates and loads the bundled `Welcome.md` onboarding guide.
public enum WelcomeGuide {
    public static let resourceName = "Welcome"
    public static let resourceExtension = "md"
    public static let documentTitle = "Welcome.md"

    private final class BundleToken {}

    /// Search order: the host application bundle first, then `MarkDevKit` so
    /// unit tests running without an app host resolve the same resource.
    public static var defaultBundles: [Bundle] {
        [Bundle.main, Bundle(for: BundleToken.self)]
    }

    public static func resourceURL(in bundles: [Bundle] = defaultBundles) -> URL? {
        for bundle in bundles {
            if let url = bundle.url(
                forResource: resourceName,
                withExtension: resourceExtension)
            {
                return url
            }
        }
        return nil
    }

    public static func loadMarkdown(from bundles: [Bundle] = defaultBundles) -> String? {
        guard let url = resourceURL(in: bundles) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}

/// Decision for whether the initial window should present the bundled welcome
/// guide and collapse the empty left sidebar.
public struct FirstLaunchOutcome: Equatable, Sendable {
    public let shouldOpenWelcomeGuide: Bool
    public let shouldCollapseSidebar: Bool

    public init(shouldOpenWelcomeGuide: Bool, shouldCollapseSidebar: Bool) {
        self.shouldOpenWelcomeGuide = shouldOpenWelcomeGuide
        self.shouldCollapseSidebar = shouldCollapseSidebar
    }

    public static let none = FirstLaunchOutcome(
        shouldOpenWelcomeGuide: false,
        shouldCollapseSidebar: false)
}

/// Coordinates one-time first-launch onboarding across windows and launches.
///
/// Onboarding runs at most once per user profile (persisted in `UserDefaults`)
/// and at most once per process (via a one-shot lock), so a second window
/// opened in the same session never repeats the welcome note. Existing users
/// with a stored workspace session or sidebar preference see no change in
/// startup behavior.
public final class FirstLaunchOnboarding: @unchecked Sendable {
    public enum Key {
        public static let completed = "onboarding.welcomeCompleted"
        public static let showSidebar = "shell.showSidebar"
    }

    public static let shared = FirstLaunchOnboarding()

    private let lock = NSLock()
    private var evaluatedInProcess = false

    public init() {}

    /// Evaluates first-launch onboarding once per process.
    ///
    /// Call after `SessionStore.claimRestore()` and before
    /// `DocumentInbox.shared.register(...)` drains queued launch URLs so files
    /// opened from Finder, the Dock, or `open` always take priority.
    public func claimIfEligible(
        defaults: UserDefaults = .standard,
        hasRestoredSession: Bool,
        hasQueuedInboxDocuments: Bool
    ) -> FirstLaunchOutcome {
        lock.lock()
        defer { lock.unlock() }

        guard !evaluatedInProcess else { return .none }
        evaluatedInProcess = true

        if defaults.bool(forKey: Key.completed) {
            return .none
        }

        let hasStoredSession = hasRestoredSession
            || defaults.object(forKey: SessionStore.key) != nil
        let hasStoredSidebarPreference = defaults.object(forKey: Key.showSidebar) != nil

        if hasStoredSession || hasStoredSidebarPreference || hasQueuedInboxDocuments {
            defaults.set(true, forKey: Key.completed)
            return .none
        }

        defaults.set(true, forKey: Key.completed)
        return FirstLaunchOutcome(
            shouldOpenWelcomeGuide: true,
            shouldCollapseSidebar: true)
    }
}
