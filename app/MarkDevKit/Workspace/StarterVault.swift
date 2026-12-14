//
//  StarterVault.swift
//  MarkDevKit
//
//  Bundled starter vault installation and first-run welcome onboarding state.
//

import Darwin
import Foundation

/// Copies the bundled 4-note starter vault into a user-chosen folder without
/// ever overwriting existing files or directories.
public enum StarterVaultInstaller {
    public static let folderName = "MarkDev Starter Vault"
    public static let welcomeFilename = "Welcome.md"
    public static let bundledResourceName = "StarterVault"
    public static let expectedFilenames: [String] = [
        "Welcome.md",
        "Math and Diagrams.md",
        "Linking Notes.md",
        "Shortcuts.md",
    ]

    public struct InstallResult: Equatable, Sendable {
        public let vaultRoot: URL
        public let welcomeURL: URL

        public init(vaultRoot: URL, welcomeURL: URL) {
            self.vaultRoot = vaultRoot
            self.welcomeURL = welcomeURL
        }
    }

    /// Resolves the bundled `StarterVault` directory inside `bundle`.
    ///
    /// The folder is a resource of MarkDevKit itself, so the default is the
    /// framework's own bundle rather than `.main`: the app and the test
    /// runner then resolve it through the same lookup.
    public static func bundledSourceDirectory(
        in bundle: Bundle = Bundle(for: StarterVaultBundleToken.self)
    ) -> URL? {
        bundle.url(forResource: bundledResourceName, withExtension: nil)
    }

    /// Reads the bundled `Welcome.md` sample note into memory without writing
    /// anything to disk.
    public static func loadSampleNote(from sourceDirectory: URL) throws -> String {
        guard BoundedRegularFileReader.hasLocalFileAuthority(sourceDirectory) else {
            throw WorkspaceError.unsupportedLocation(sourceDirectory)
        }
        let welcomeURL = sourceDirectory.standardizedFileURL
            .appendingPathComponent(welcomeFilename, isDirectory: false)
        guard isRegularFile(at: welcomeURL) else {
            throw WorkspaceError.documentUnavailable(welcomeURL)
        }
        return try String(contentsOf: welcomeURL, encoding: .utf8)
    }

    /// Creates `<parentDirectory>/MarkDev Starter Vault` and copies the bundled
    /// Markdown notes into it without overwriting any existing entry.
    public static func install(
        from sourceDirectory: URL,
        into parentDirectory: URL
    ) throws -> InstallResult {
        guard BoundedRegularFileReader.hasLocalFileAuthority(sourceDirectory) else {
            throw WorkspaceError.unsupportedLocation(sourceDirectory)
        }
        guard BoundedRegularFileReader.hasLocalFileAuthority(parentDirectory) else {
            throw WorkspaceError.unsupportedLocation(parentDirectory)
        }

        let normalizedSource = sourceDirectory.standardizedFileURL
        let normalizedParent = parentDirectory.standardizedFileURL

        var isParentDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalizedParent.path, isDirectory: &isParentDir),
            isParentDir.boolValue
        else {
            throw WorkspaceError.unsafeDestination(normalizedParent)
        }

        let destination = normalizedParent.appendingPathComponent(folderName, isDirectory: true)

        // Check with `lstat` so even a dangling symlink is caught and never overwritten.
        var existingStat = stat()
        if lstat(destination.path, &existingStat) == 0 {
            throw WorkspaceError.destinationExists(existingEntry(at: destination))
        }

        // Validate every expected note exists as a regular file before touching disk.
        var payloads: [(filename: String, data: Data)] = []
        payloads.reserveCapacity(expectedFilenames.count)
        for filename in expectedFilenames {
            let sourceFile = normalizedSource.appendingPathComponent(filename, isDirectory: false)
            guard isRegularFile(at: sourceFile) else {
                throw WorkspaceError.documentUnavailable(sourceFile)
            }
            let data = try Data(contentsOf: sourceFile)
            payloads.append((filename: filename, data: data))
        }

        // Atomic directory creation: fails with EEXIST if another process raced us.
        if mkdir(destination.path, 0o755) != 0 {
            if errno == EEXIST {
                throw WorkspaceError.destinationExists(existingEntry(at: destination))
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var writtenFiles: [URL] = []
        do {
            for entry in payloads {
                let target = destination.appendingPathComponent(entry.filename, isDirectory: false)
                try entry.data.write(to: target, options: .withoutOverwriting)
                writtenFiles.append(target)
            }
        } catch {
            // Roll back only the files and directory we just created.
            for file in writtenFiles {
                try? FileManager.default.removeItem(at: file)
            }
            _ = rmdir(destination.path)
            throw error
        }

        let welcomeURL = destination.appendingPathComponent(welcomeFilename, isDirectory: false)
        return InstallResult(vaultRoot: destination, welcomeURL: welcomeURL)
    }

    /// The colliding entry named as what it is: a directory URL only when a
    /// directory is there. `destination` is built as a directory, and naming
    /// a file or a dangling link with a trailing slash reports a different
    /// item from the one the reader has to move.
    private static func existingEntry(at destination: URL) -> URL {
        var st = stat()
        let isDirectory = lstat(destination.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
        return URL(fileURLWithPath: destination.path, isDirectory: isDirectory)
    }

    private static func isRegularFile(at url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        return (st.st_mode & S_IFMT) == S_IFREG
    }
}

/// Anchors `Bundle(for:)` to MarkDevKit.framework.
public final class StarterVaultBundleToken {}

/// Persists whether first-run welcome onboarding has already been shown or
/// suppressed (e.g. via session restore or opening a file from Finder).
public enum WelcomeOnboardingStore {
    public static let hasSeenWelcomeKey = "onboarding.hasSeenWelcome"

    /// Evaluates whether the welcome sheet should auto-present on launch.
    ///
    /// Returns `true` only on a clean first launch with no restored session
    /// and no pending Finder/Launch Services files. Marks onboarding as seen
    /// in all cases so second windows and subsequent launches never
    /// auto-present the sheet.
    @discardableResult
    public static func evaluateFirstLaunch(
        restoredSession: Bool,
        hasPendingInboxDocuments: Bool,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard !defaults.bool(forKey: hasSeenWelcomeKey) else {
            return false
        }
        defaults.set(true, forKey: hasSeenWelcomeKey)
        return !restoredSession && !hasPendingInboxDocuments
    }

    public static func markSeen(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: hasSeenWelcomeKey)
    }

    public static func hasSeen(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: hasSeenWelcomeKey)
    }
}
