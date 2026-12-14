//
//  VaultIndex.swift
//  MarkDevKit
//
//  Swift access to the Rust vault index.
//

import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

private enum VaultBoundary {
    static let maximumPathBytes = 4 * 1_024
    static let maximumQueryBytes = 4 * 1_024
    static let maximumSearchResults = 1_000
    /// Target JSON chunk size for `md_vault_apply_batch` (well under Rust's
    /// 32 MiB `VAULT_MAX_BATCH_BYTES` cap after JSON escaping overhead).
    static let maximumBatchChunkBytes = 12 * 1_024 * 1_024

    static func acceptsCString(_ value: String, maximumBytes: Int, allowEmpty: Bool = false)
        -> Bool
    {
        (allowEmpty || !value.isEmpty)
            && !value.utf8.contains(0)
            && value.utf8.count <= maximumBytes
    }

    static func acceptsOptionalCString(_ value: String?, maximumBytes: Int) -> Bool {
        guard let value, !value.isEmpty else { return true }
        return acceptsCString(value, maximumBytes: maximumBytes)
    }
}

/// Consistent inspector results read from a single immutable vault snapshot.
public struct InspectorSnapshot: Sendable, Equatable {
    public let revision: UInt64
    public let backlinks: [Backlink]
    public let unlinkedMentions: [UnlinkedMention]
    public let outgoingLinks: [OutgoingLink]

    public init(
        revision: UInt64,
        backlinks: [Backlink],
        unlinkedMentions: [UnlinkedMention],
        outgoingLinks: [OutgoingLink]
    ) {
        self.revision = revision
        self.backlinks = backlinks
        self.unlinkedMentions = unlinkedMentions
        self.outgoingLinks = outgoingLinks
    }

    public static let empty = InspectorSnapshot(
        revision: 0, backlinks: [], unlinkedMentions: [], outgoingLinks: [])
}

#if canImport(CMarkDev)
    /// Reference-counted owner of a Rust `MDVaultHandle`.
    ///
    /// Keeping the raw pointer inside an ARC class lets readers and background
    /// tasks retain the handle for the duration of an FFI call without holding
    /// a mutex across Rust work. When a vault closes or switches, `VaultIndex`
    /// detaches the snapshot callback and swaps the pointer immediately; the
    /// underlying Rust service stops and frees once the last in-flight caller
    /// releases its reference.
    private final class ManagedVaultHandle: @unchecked Sendable {
        let raw: OpaquePointer
        let identity: UUID
        /// Admits mutations (renames, replaces) one at a time, and only while
        /// this is the vault the index is using. Checking the index's current
        /// handle and then calling Rust was two steps, and a vault switch
        /// between them let a rename land on the vault the reader had already
        /// left. Retirement takes the same lock, so a mutation is either
        /// admitted before the switch, and finishes before it returns, or
        /// refused. Reads use private `MDVaultSnapshotHandle`s and never
        /// touch this.
        private let mutationLock = NSLock()
        private var retired = false

        init(_ raw: OpaquePointer, identity: UUID = UUID()) {
            self.raw = raw
            self.identity = identity
        }

        func detachCallback() {
            md_vault_set_on_snapshot(raw, nil, nil, nil)
        }

        /// Runs `body` as this vault's one mutation in flight, or throws
        /// `superseded` if the index has already moved to another vault.
        func mutate<T>(_ body: () throws -> T) throws -> T {
            try mutationLock.withLock {
                guard !retired else { throw VaultIndexError.superseded }
                VaultIndex.mutationWillReachCoreForTesting?()
                return try body()
            }
        }

        /// Refuses every later mutation. Waits for one already admitted, which
        /// is what makes "after the switch" mean "after anything that started
        /// before it".
        func retire() {
            mutationLock.withLock { retired = true }
        }

        deinit {
            VaultIndex.handleReleasedForTesting?(Thread.isMainThread)
            md_vault_set_on_snapshot(raw, nil, nil, nil)
            md_vault_free(raw)
        }
    }

    /// Takes a replaced handle out of service, then lets it go off the main
    /// thread. Freeing a `ManagedVaultHandle` joins Rust's indexing worker,
    /// which may be in the middle of a batch, a rename or a replace; doing that
    /// on the main thread froze the window for as long as the work took. The
    /// box is the only strong reference the caller keeps, so the last release
    /// happens in the detached task, not wherever the swap happened to run.
    private final class RetiringVaultHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var handle: ManagedVaultHandle?

        init(_ handle: ManagedVaultHandle) {
            self.handle = handle
        }

        func retire() {
            if let retiring = lock.withLock({ handle }) {
                retiring.retire()
                retiring.detachCallback()
            }
            Task.detached(priority: .utility) { [self] in
                lock.withLock { handle = nil }
            }
        }
    }

    private final class SnapshotCallbackBox: @unchecked Sendable {
        weak var owner: VaultIndex?
        let identity: UUID

        init(owner: VaultIndex, identity: UUID) {
            self.owner = owner
            self.identity = identity
        }
    }

    private struct VaultBatchUpdateItem: Encodable, Sendable {
        let path: String
        let text: String
    }

    private struct VaultBatchPayload: Encodable, Sendable {
        let updates: [VaultBatchUpdateItem]
        let removals: [String]
    }
#endif

private func vaultSaturatedAdd(_ lhs: Int, _ rhs: Int) -> Int {
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? Int.max : sum
}

/// One exact version of graph-relevant vault content.
///
/// `revision` remains the public, monotonic progress value readers already
/// consume. It saturates instead of wrapping at `UInt64.max`; `identity`
/// changes on every accepted mutation, so an internal cache key never aliases
/// an ancient version even after the display revision is exhausted.
struct VaultContentVersion: Hashable, Sendable {
    let revision: UInt64
    private let identity = UUID()

    init(revision: UInt64 = 0) {
        self.revision = revision
    }

    func advanced() -> VaultContentVersion {
        VaultContentVersion(
            revision: revision == UInt64.max ? UInt64.max : revision + 1)
    }
}

/// A link pointing at the current note.
public struct Backlink: Codable, Identifiable, Sendable, Hashable {
    public let path: String
    public let title: String
    /// The line the link came from, for context.
    public let context: String
    public let line: UInt32
    /// UTF-16 offset of the link in the source note.
    public let offset: UInt32

    public var id: String { "\(path):\(line):\(offset)" }
}

/// A note naming this one without linking to it.
public struct UnlinkedMention: Codable, Identifiable, Sendable, Hashable {
    public let path: String
    public let title: String
    public let context: String
    public let line: UInt32
    public let offset: UInt32

    public var id: String { "\(path):\(line):\(offset)" }
}

/// A link a note points *out* at, and where it lands.
public struct OutgoingLink: Codable, Identifiable, Sendable, Hashable {
    /// The target as written, without the `#anchor` or `|alias`.
    public let target: String
    public let anchor: String?
    /// What the reader sees — the alias when there is one.
    public let display: String
    public let line: UInt32
    /// UTF-16 offset of the link in the note it was written in.
    public let offset: UInt32
    /// Vault-relative path of the note it resolves to, or `nil` when broken.
    public let path: String?

    public var id: String { "\(line):\(offset):\(target)" }
}

/// A full-text search hit.
public struct SearchHit: Codable, Identifiable, Sendable, Hashable {
    public let path: String
    public let title: String
    public let context: String
    public let line: UInt32
    public let score: UInt32

    public var id: String { "\(path):\(line)" }
}

/// Structured query options for vault-wide full-text search and replace.
public struct VaultSearchQuery: Codable, Equatable, Hashable, Sendable {
    public var query: String
    public var caseSensitive: Bool
    public var wholeWord: Bool
    public var regex: Bool
    public var pathPrefix: String?
    public var tag: String?
    public var replaceWith: String?
    public var limit: UInt32?

    enum CodingKeys: String, CodingKey {
        case query
        case caseSensitive = "case_sensitive"
        case wholeWord = "whole_word"
        case regex
        case pathPrefix = "path_prefix"
        case tag
        case replaceWith = "replace_with"
        case limit
    }

    public init(
        query: String,
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        regex: Bool = false,
        pathPrefix: String? = nil,
        tag: String? = nil,
        replaceWith: String? = nil,
        limit: UInt32? = nil
    ) {
        self.query = query
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.regex = regex
        self.pathPrefix = pathPrefix
        self.tag = tag
        self.replaceWith = replaceWith
        self.limit = limit
    }
}

/// One matched occurrence inside a note, with UTF-16 offsets for the editor.
public struct VaultSearchMatch: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let line: UInt32
    public let offset: UInt32
    public let length: UInt32
    public let lineText: String
    public let matchStart: UInt32
    public let matchEnd: UInt32
    public let replacement: String?

    public var id: String { "\(line):\(offset):\(length)" }

    enum CodingKeys: String, CodingKey {
        case line
        case offset
        case length
        case lineText = "line_text"
        case matchStart = "match_start"
        case matchEnd = "match_end"
        case replacement
    }

    public init(
        line: UInt32,
        offset: UInt32,
        length: UInt32,
        lineText: String,
        matchStart: UInt32,
        matchEnd: UInt32,
        replacement: String? = nil
    ) {
        self.line = line
        self.offset = offset
        self.length = length
        self.lineText = lineText
        self.matchStart = matchStart
        self.matchEnd = matchEnd
        self.replacement = replacement
    }
}

/// All matches within a single note, ordered by offset.
public struct VaultSearchFileGroup: Codable, Identifiable, Equatable, Hashable, Sendable {
    public let path: String
    public let title: String
    /// The core's fingerprint of the exact text these matches were found in.
    /// Replace sends it back, and a file whose disk text no longer has it is
    /// left alone rather than rewritten from offsets that describe a
    /// different document.
    public let fingerprint: String
    public let matches: [VaultSearchMatch]

    public var id: String { path }

    public init(path: String, title: String, fingerprint: String, matches: [VaultSearchMatch]) {
        self.path = path
        self.title = title
        self.fingerprint = fingerprint
        self.matches = matches
    }
}

/// File-grouped response for a structured vault search.
public struct VaultSearchResponse: Codable, Equatable, Sendable {
    public let files: [VaultSearchFileGroup]
    public let totalMatches: UInt32
    public let truncated: Bool
    public let error: String?

    public static let empty = VaultSearchResponse(
        files: [],
        totalMatches: 0,
        truncated: false,
        error: nil)

    enum CodingKeys: String, CodingKey {
        case files
        case totalMatches = "total_matches"
        case truncated
        case error
    }

    public init(
        files: [VaultSearchFileGroup],
        totalMatches: UInt32,
        truncated: Bool,
        error: String?
    ) {
        self.files = files
        self.totalMatches = totalMatches
        self.truncated = truncated
        self.error = error
    }
}

/// Request payload for a cross-file replace operation across the vault.
public struct VaultReplaceRequest: Codable, Equatable, Sendable {
    public var query: VaultSearchQuery
    public var replacement: String
    public var includedPaths: [String]?
    public var excludedPaths: [String]
    public var excludedOffsets: [String: [UInt32]]
    /// Each previewed file's ``VaultSearchFileGroup/fingerprint``. Only these
    /// files are rewritten, and only while their disk text still matches.
    public var expectedFingerprints: [String: String]

    enum CodingKeys: String, CodingKey {
        case query
        case replacement
        case includedPaths = "included_paths"
        case excludedPaths = "excluded_paths"
        case excludedOffsets = "excluded_offsets"
        case expectedFingerprints = "expected_fingerprints"
    }

    public init(
        query: VaultSearchQuery,
        replacement: String,
        includedPaths: [String]? = nil,
        excludedPaths: [String] = [],
        excludedOffsets: [String: [UInt32]] = [:],
        expectedFingerprints: [String: String] = [:]
    ) {
        self.query = query
        self.replacement = replacement
        self.includedPaths = includedPaths
        self.excludedPaths = excludedPaths
        self.excludedOffsets = excludedOffsets
        self.expectedFingerprints = expectedFingerprints
    }
}

/// Result of a two-phase atomic cross-file replace across the vault.
public struct VaultReplaceOutcome: Codable, Equatable, Sendable {
    public let replacedFiles: UInt32
    public let replacedMatches: UInt32
    public let skippedFiles: [String]
    /// Files whose disk text changed after the preview; left untouched.
    public let staleFiles: [String]
    public let failedFiles: [String]
    public let complete: Bool
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case replacedFiles = "replaced_files"
        case replacedMatches = "replaced_matches"
        case skippedFiles = "skipped_files"
        case staleFiles = "stale_files"
        case failedFiles = "failed_files"
        case complete
        case error
    }

    public init(
        replacedFiles: UInt32,
        replacedMatches: UInt32,
        skippedFiles: [String],
        staleFiles: [String] = [],
        failedFiles: [String],
        complete: Bool,
        error: String?
    ) {
        self.replacedFiles = replacedFiles
        self.replacedMatches = replacedMatches
        self.skippedFiles = skippedFiles
        self.staleFiles = staleFiles
        self.failedFiles = failedFiles
        self.complete = complete
        self.error = error
    }
}

/// What a rename changed, so the UI can say "rewrote 3 links" instead of
/// a bare success that reads like nothing happened.
public struct RenameOutcome: Equatable, Sendable {
    public let rewrittenNotes: Int
    public let rewrittenLinks: Int
    /// Rewrites that failed after the source note had already moved.
    public let failedRewrites: Int
    /// False means the file move happened but one or more link rewrites did
    /// not, so callers must surface a partial result rather than success.
    public let isComplete: Bool

    public init(
        rewrittenNotes: Int,
        rewrittenLinks: Int,
        failedRewrites: Int = 0,
        isComplete: Bool = true
    ) {
        self.rewrittenNotes = rewrittenNotes
        self.rewrittenLinks = rewrittenLinks
        self.failedRewrites = failedRewrites
        self.isComplete = isComplete
    }
}

public enum VaultIndexError: Error, Equatable, LocalizedError {
    case invalidRoot
    case openFailed
    case renameRefused
    case superseded

    public var errorDescription: String? {
        switch self {
        case .invalidRoot:
            "That vault location is not a safe local folder."
        case .openFailed:
            "The vault index could not be opened."
        case .renameRefused:
            "The note could not be moved safely."
        case .superseded:
            "A newer vault operation replaced this one."
        }
    }
}

#if canImport(CMarkDev)
    /// Temporary owner used to move a freshly built Rust index from a detached
    /// scan into the MainActor object without leaking or double-freeing it.
    private final class PreparedVaultCore: @unchecked Sendable {
        private let lock = NSLock()
        private var handle: OpaquePointer?

        init(_ handle: OpaquePointer) {
            self.handle = handle
        }

        deinit {
            lock.lock()
            let retained = handle
            handle = nil
            lock.unlock()
            if let retained { md_vault_free(retained) }
        }

        func take() -> OpaquePointer? {
            lock.lock()
            defer { lock.unlock() }
            let retained = handle
            handle = nil
            return retained
        }
    }
#endif

private struct PreparedVaultOpen: @unchecked Sendable {
    let root: URL
    let noteCount: Int
    let scanStatus: VaultInitialScanStatus?
    #if canImport(CMarkDev)
        let core: PreparedVaultCore
    #endif
}

/// Whether an editor-buffer update crossed and changed the Rust index.
public enum VaultUpdateResult: Equatable, Sendable {
    case rejected
    case unchanged
    case changed
}

/// A top-level directory that consumed scan budget or had skipped items.
public struct SkippedDirectoryStat: Codable, Equatable, Sendable {
    public let path: String
    public let count: UInt64

    public init(path: String, count: UInt64) {
        self.path = path
        self.count = count
    }
}

/// Exact coverage of the bounded scan performed when a Rust vault opens.
public struct VaultInitialScanStatus: Codable, Equatable, Sendable {
    public let scanPerformed: Bool
    public let visitedEntries: UInt64
    public let discoveredFiles: UInt64
    public let discoveredBytes: UInt64
    public let selectedFiles: UInt64
    public let selectedBytes: UInt64
    public let indexedFiles: UInt64
    public let indexedBytes: UInt64
    public let skippedFiles: UInt64
    public let skippedSymlinks: UInt64
    public let unreadableDirectories: UInt64
    public let unreadableEntries: UInt64
    public let unreadableFiles: UInt64
    public let oversizedFiles: UInt64
    public let hitDepthLimit: Bool
    public let hitEntryLimit: Bool
    public let hitTotalByteLimit: Bool
    public let topSkippedDirectories: [SkippedDirectoryStat]

    public var isComplete: Bool {
        scanPerformed && !hitDepthLimit && !hitEntryLimit && !hitTotalByteLimit
            && skippedFiles == 0 && unreadableDirectories == 0 && unreadableEntries == 0
            && unreadableFiles == 0 && oversizedFiles == 0
    }

    /// Privacy-bounded human-readable summary explaining why an initial scan
    /// stopped short of complete coverage.
    public var incompleteSummaryMessage: String {
        let topNames = topSkippedDirectories.prefix(3).compactMap { stat -> String? in
            let name = URL(fileURLWithPath: stat.path).lastPathComponent
            guard !name.isEmpty else { return nil }
            return WorkspaceIOFailure.safeDisplayName(URL(fileURLWithPath: name))
        }
        let folderHint = topNames.isEmpty
            ? ""
            : " (largest folders: \(topNames.joined(separator: ", ")))"

        if hitEntryLimit {
            return "The vault opened, but the scan hit the entry limit\(folderHint). Check Diagnostics for coverage."
        }
        if hitDepthLimit {
            return "The vault opened, but some deeply nested folders were skipped\(folderHint). Check Diagnostics for coverage."
        }
        if hitTotalByteLimit || oversizedFiles > 0 {
            return "The vault opened, but some large files were skipped\(folderHint). Check Diagnostics for coverage."
        }
        return "The vault opened, but some files were skipped\(folderHint). Check Diagnostics for coverage."
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scanPerformed = try container.decode(Bool.self, forKey: .scanPerformed)
        visitedEntries = try container.decode(UInt64.self, forKey: .visitedEntries)
        discoveredFiles = try container.decode(UInt64.self, forKey: .discoveredFiles)
        discoveredBytes = try container.decode(UInt64.self, forKey: .discoveredBytes)
        selectedFiles = try container.decode(UInt64.self, forKey: .selectedFiles)
        selectedBytes = try container.decode(UInt64.self, forKey: .selectedBytes)
        indexedFiles = try container.decode(UInt64.self, forKey: .indexedFiles)
        indexedBytes = try container.decode(UInt64.self, forKey: .indexedBytes)
        skippedFiles = try container.decode(UInt64.self, forKey: .skippedFiles)
        skippedSymlinks = try container.decode(UInt64.self, forKey: .skippedSymlinks)
        unreadableDirectories = try container.decode(UInt64.self, forKey: .unreadableDirectories)
        unreadableEntries = try container.decode(UInt64.self, forKey: .unreadableEntries)
        unreadableFiles = try container.decode(UInt64.self, forKey: .unreadableFiles)
        oversizedFiles = try container.decode(UInt64.self, forKey: .oversizedFiles)
        hitDepthLimit = try container.decode(Bool.self, forKey: .hitDepthLimit)
        hitEntryLimit = try container.decode(Bool.self, forKey: .hitEntryLimit)
        hitTotalByteLimit = try container.decode(Bool.self, forKey: .hitTotalByteLimit)
        topSkippedDirectories =
            try container.decodeIfPresent(
                [SkippedDirectoryStat].self, forKey: .topSkippedDirectories) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case scanPerformed = "scan_performed"
        case visitedEntries = "visited_entries"
        case discoveredFiles = "discovered_files"
        case discoveredBytes = "discovered_bytes"
        case selectedFiles = "selected_files"
        case selectedBytes = "selected_bytes"
        case indexedFiles = "indexed_files"
        case indexedBytes = "indexed_bytes"
        case skippedFiles = "skipped_files"
        case skippedSymlinks = "skipped_symlinks"
        case unreadableDirectories = "unreadable_directories"
        case unreadableEntries = "unreadable_entries"
        case unreadableFiles = "unreadable_files"
        case oversizedFiles = "oversized_files"
        case hitDepthLimit = "hit_depth_limit"
        case hitEntryLimit = "hit_entry_limit"
        case hitTotalByteLimit = "hit_total_byte_limit"
        case topSkippedDirectories = "top_skipped_directories"
    }
}

/// What a catch-up sweep changed and whether it covered the whole vault.
public struct VaultReconciliationResult: Equatable, Sendable {
    public let changedNotes: Int
    public let scan: FileTree.ScanResult
    public let unreadableFiles: Int
    /// Files that passed the inventory size check but exceeded the bound when
    /// opened, for example because another process grew them between phases.
    public let oversizedFilesDuringRead: Int
    /// Actual UTF-8 bytes accepted during the read phase.
    public let bytesRead: Int
    /// A file grew beyond the aggregate allowance after inventory.
    public let hitTotalByteLimitDuringRead: Bool

    public var oversizedFiles: Int {
        let (sum, overflow) = scan.oversizedFiles.addingReportingOverflow(
            oversizedFilesDuringRead)
        return overflow ? Int.max : sum
    }

    /// `false` means absence from the scan was not used as proof of deletion.
    public var isComplete: Bool {
        scan.isComplete && unreadableFiles == 0 && oversizedFilesDuringRead == 0
            && !hitTotalByteLimitDuringRead
    }
}

/// The wire shape `md_vault_rename` answers with. Kept private: the decoded
/// ``RenameOutcome`` above is the public spelling.
private struct RenameOutcomePayload: Decodable {
    let rewritten_notes: UInt32
    let rewritten_links: UInt32
    let failed_rewrites: UInt32
    let complete: Bool
}

/// A heading, for the outline.
public struct VaultHeading: Codable, Identifiable, Sendable, Hashable {
    public let level: UInt8
    public let text: String
    /// UTF-16 offset, so the editor can scroll straight to it.
    public let offset: UInt32
    public let line: UInt32

    public var id: String { "\(line):\(offset)" }

    public init(level: UInt8, text: String, offset: UInt32, line: UInt32) {
        self.level = level
        self.text = text
        self.offset = offset
        self.line = line
    }
}

/// A tag and how many notes carry it.
public struct TagCount: Codable, Identifiable, Sendable, Hashable {
    public let tag: String
    public let count: UInt32

    public var id: String { tag }
}

/// Where a `[[wikilink]]` points.
public struct LinkResolution: Codable, Sendable, Hashable {
    public let path: String
    /// UTF-16 offset of the anchored heading, when the link had one.
    public let offset: UInt32?
}

/// The indexed vault.
///
/// # Why this boundary is JSON
///
/// The editor crosses the FFI on every keystroke and uses flat struct buffers
/// for it. These queries run when a note is opened or a search is typed —
/// far less often, over nested variable-length data. JSON keeps the boundary
/// small and legible; the cost is invisible at this frequency.
@MainActor
public final class VaultIndex {
    public private(set) var root: URL?
    public private(set) var noteCount: Int = 0
    /// Advances whenever graph-relevant indexed content may have changed,
    /// including edits and renames that leave the number of notes unchanged.
    public var contentRevision: UInt64 { contentVersion.revision }
    /// Canonical cache authority. Unlike the public finite revision, this
    /// remains distinguishable across every accepted content transition.
    private(set) var contentVersion = VaultContentVersion()
    /// Published Rust snapshot revision for the currently open vault.
    public private(set) var snapshotRevision: UInt64 = 0
    /// Retains coverage evidence for diagnostics and callers using the legacy
    /// integer-returning reconciliation entry point.
    public private(set) var lastReconciliationResult: VaultReconciliationResult?
    /// Coverage of the Rust scan that populated this instance at open time.
    public private(set) var initialScanStatus: VaultInitialScanStatus?
    private let diagnostics: DiagnosticsEmitter
    private var lastPublishedRevision: UInt64 = 0
    private var snapshotObservers: [UUID: @MainActor (UInt64) -> Void] = [:]

    #if canImport(CMarkDev)
        // Guards only reading or swapping `managedHandle` (nanoseconds, never
        // held across any Rust FFI call). All reads execute concurrently
        // against immutable `MDVaultSnapshotHandle`s without acquiring any
        // write mutex; all mutations run on Rust's background indexing worker.
        private let handleLock = NSLock()
        nonisolated(unsafe) private var managedHandle: ManagedVaultHandle?
    #endif

    public init(diagnostics: DiagnosticsEmitter = .shared) {
        self.diagnostics = diagnostics
    }

    deinit {
        #if canImport(CMarkDev)
            let old = handleLock.withLock { () -> RetiringVaultHandle? in
                let existing = managedHandle
                managedHandle = nil
                return existing.map(RetiringVaultHandle.init)
            }
            old?.retire()
        #endif
    }

    /// Registers a `@MainActor` observer invoked whenever the background Rust
    /// indexing service publishes a newer immutable snapshot revision.
    @discardableResult
    public func observeSnapshots(_ handler: @escaping @MainActor (UInt64) -> Void) -> UUID {
        let token = UUID()
        snapshotObservers[token] = handler
        return token
    }

    /// Unregisters a previously registered snapshot observer.
    public func removeSnapshotObserver(_ token: UUID) {
        snapshotObservers.removeValue(forKey: token)
    }

    #if canImport(CMarkDev)
        private nonisolated func currentHandle() -> ManagedVaultHandle? {
            handleLock.withLock { managedHandle }
        }

        private func replaceHandle(with newHandle: ManagedVaultHandle?) {
            let old = handleLock.withLock { () -> RetiringVaultHandle? in
                let existing = managedHandle
                managedHandle = newHandle
                return existing.map(RetiringVaultHandle.init)
            }
            old?.retire()
            if let newHandle {
                attachSnapshotCallback(to: newHandle)
            }
        }

        private func attachSnapshotCallback(to managed: ManagedVaultHandle) {
            let box = SnapshotCallbackBox(owner: self, identity: managed.identity)
            let rawBox = Unmanaged.passRetained(box).toOpaque()
            md_vault_set_on_snapshot(
                managed.raw,
                { context, revision, noteCount in
                    guard let context else { return }
                    let box = Unmanaged<SnapshotCallbackBox>
                        .fromOpaque(context)
                        .takeUnretainedValue()
                    let identity = box.identity
                    Task { @MainActor [weak owner = box.owner] in
                        owner?.handlePublishedSnapshot(
                            identity: identity,
                            revision: revision,
                            noteCount: Int(noteCount))
                    }
                },
                rawBox,
                { context in
                    guard let context else { return }
                    Unmanaged<SnapshotCallbackBox>.fromOpaque(context).release()
                })
        }

        private func handlePublishedSnapshot(
            identity: UUID,
            revision: UInt64,
            noteCount: Int
        ) {
            guard currentHandle()?.identity == identity else { return }
            guard revision > lastPublishedRevision else { return }
            lastPublishedRevision = revision
            snapshotRevision = revision
            self.noteCount = noteCount
            contentVersion = contentVersion.advanced()
            notifySnapshotObservers(revision: revision)
        }

        private func recordSyncRevision(for managed: ManagedVaultHandle) {
            let rev = md_vault_revision(managed.raw)
            let count = Int(md_vault_note_count(managed.raw))
            noteCount = count
            if rev > lastPublishedRevision {
                lastPublishedRevision = rev
                snapshotRevision = rev
            }
            contentVersion = contentVersion.advanced()
            notifySnapshotObservers(revision: snapshotRevision)
        }
    #endif

    private func notifySnapshotObservers(revision: UInt64) {
        let observers = Array(snapshotObservers.values)
        for observer in observers {
            observer(revision)
        }
    }

    /// Indexes every Markdown file under `root`.
    ///
    /// Walking and parsing happen in Rust, which is fast enough that a
    /// personal vault indexes in the time it takes the window to appear.
    public func open(_ root: URL) {
        guard BoundedRegularFileReader.hasLocalFileAuthority(root) else {
            #if canImport(CMarkDev)
                replaceHandle(with: nil)
            #endif
            noteCount = 0
            initialScanStatus = nil
            snapshotRevision = 0
            lastPublishedRevision = 0
            self.root = nil
            lastReconciliationResult = nil
            contentVersion = contentVersion.advanced()
            notifySnapshotObservers(revision: 0)
            return
        }
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        lastReconciliationResult = nil
        #if canImport(CMarkDev)
            let rawHandle: OpaquePointer?
            if VaultBoundary.acceptsCString(
                root.path, maximumBytes: VaultBoundary.maximumPathBytes)
            {
                rawHandle = root.path.withCString { md_vault_open($0) }
            } else {
                rawHandle = nil
            }
            let managed = rawHandle.map { ManagedVaultHandle($0) }
            let initialCount: Int
            let initialStatus: VaultInitialScanStatus?
            let initialRev: UInt64
            if let managed, let snap = md_vault_snapshot(managed.raw) {
                defer { md_vault_snapshot_free(snap) }
                initialCount = Int(md_vault_snapshot_note_count(snap))
                initialStatus = decode(md_vault_snapshot_scan_status(snap))
                initialRev = md_vault_snapshot_revision(snap)
            } else {
                initialCount = 0
                initialStatus = nil
                initialRev = 0
            }
            replaceHandle(with: managed)
            noteCount = initialCount
            initialScanStatus = initialStatus
            snapshotRevision = initialRev
            lastPublishedRevision = initialRev
            self.root = root
            contentVersion = contentVersion.advanced()
            if let initialScanStatus, !initialScanStatus.isComplete {
                recordIncompleteInitialScan(initialScanStatus)
            }
            notifySnapshotObservers(revision: initialRev)
        #else
            self.root = root
            initialScanStatus = nil
            snapshotRevision = 0
            lastPublishedRevision = 0
        #endif
    }

    /// Opens and scans a vault outside MainActor, then swaps the complete Rust
    /// handle in one atomic commit. Cancellation before or after the blocking
    /// scan frees the prepared handle and leaves the live index untouched.
    public func openAsync(_ root: URL) async throws {
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try Self.prepareOpen(root)
        }
        let prepared = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()

        #if canImport(CMarkDev)
            guard let preparedHandle = prepared.core.take() else {
                throw VaultIndexError.superseded
            }
            let managed = ManagedVaultHandle(preparedHandle)
            let initialRev = md_vault_revision(managed.raw)
            replaceHandle(with: managed)
            noteCount = prepared.noteCount
            initialScanStatus = prepared.scanStatus
            snapshotRevision = initialRev
            lastPublishedRevision = initialRev
        #else
            noteCount = prepared.noteCount
            initialScanStatus = prepared.scanStatus
            snapshotRevision = 0
            lastPublishedRevision = 0
        #endif
        self.root = prepared.root
        lastReconciliationResult = nil
        contentVersion = contentVersion.advanced()
        if let status = initialScanStatus, !status.isComplete {
            recordIncompleteInitialScan(status)
        }
        notifySnapshotObservers(revision: snapshotRevision)
    }

    private nonisolated static func prepareOpen(_ requestedRoot: URL) throws
        -> PreparedVaultOpen
    {
        guard BoundedRegularFileReader.hasLocalFileAuthority(requestedRoot),
            !Task.isCancelled
        else {
            if Task.isCancelled { throw CancellationError() }
            throw VaultIndexError.invalidRoot
        }
        let retainedDirectory: SecureLocalDirectoryHandle
        do {
            retainedDirectory = try SecureLocalDirectoryHandle(
                opening: requestedRoot,
                cancellationCheck: { Task.isCancelled })
        } catch SecureLocalFileError.cancelled {
            throw CancellationError()
        } catch {
            throw VaultIndexError.invalidRoot
        }
        let canonicalRoot = retainedDirectory.url.standardizedFileURL
        guard VaultBoundary.acceptsCString(
            canonicalRoot.path,
            maximumBytes: VaultBoundary.maximumPathBytes)
        else { throw VaultIndexError.invalidRoot }
        try retainedDirectory.verifyLocation()

        #if canImport(CMarkDev)
            guard !Task.isCancelled,
                let handle = canonicalRoot.path.withCString({ md_vault_open($0) })
            else {
                if Task.isCancelled { throw CancellationError() }
                throw VaultIndexError.openFailed
            }
            let core = PreparedVaultCore(handle)
            let count = Int(md_vault_note_count(handle))
            let status: VaultInitialScanStatus? = decodeBorrowed(
                md_vault_scan_status(handle))
            try retainedDirectory.verifyLocation()
            if Task.isCancelled { throw CancellationError() }
            return PreparedVaultOpen(
                root: canonicalRoot,
                noteCount: count,
                scanStatus: status,
                core: core)
        #else
            if Task.isCancelled { throw CancellationError() }
            return PreparedVaultOpen(
                root: canonicalRoot,
                noteCount: 0,
                scanStatus: nil)
        #endif
    }

    #if canImport(CMarkDev)
        private nonisolated static func decodeBorrowed<T: Decodable>(
            _ pointer: UnsafePointer<CChar>?
        ) -> T? {
            guard let pointer,
                let data = String(cString: pointer).data(using: .utf8)
            else { return nil }
            return try? JSONDecoder().decode(T.self, from: data)
        }
    #endif

    /// Enqueues a note update into Rust's background coalescing channel without
    /// blocking `@MainActor` on parsing or indexing. Repeated edits to the same
    /// path before the worker drains collapse to the latest content, and
    /// registered snapshot observers are notified on `@MainActor` when the new
    /// immutable snapshot is published.
    public func enqueueUpdate(path: String, text: String) {
        #if canImport(CMarkDev)
            guard !path.isEmpty,
                path.utf8.count <= VaultBoundary.maximumPathBytes,
                text.utf8.count <= FileTree.defaultMaximumNoteBytes,
                let managed = currentHandle()
            else { return }
            let pathBytes = Array(path.utf8)
            let textBytes = Array(text.utf8)
            _ = pathBytes.withUnsafeBytes { pathBuffer in
                textBytes.withUnsafeBytes { textBuffer in
                    md_vault_enqueue_update(
                        managed.raw,
                        pathBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt(pathBuffer.count),
                        textBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt(textBuffer.count))
                }
            }
        #endif
    }

    /// Enqueues a note removal into Rust's background coalescing channel
    /// without blocking `@MainActor`.
    public func enqueueRemove(_ path: String) {
        #if canImport(CMarkDev)
            guard VaultBoundary.acceptsCString(
                path, maximumBytes: VaultBoundary.maximumPathBytes),
                let managed = currentHandle()
            else { return }
            _ = path.withCString { md_vault_enqueue_remove(managed.raw, $0) }
        #endif
    }

    /// Awaits publication of all mutations enqueued before this call without
    /// blocking `@MainActor`.
    @discardableResult
    public func flushAsync() async -> UInt64 {
        #if canImport(CMarkDev)
            guard let managed = currentHandle() else { return snapshotRevision }
            let expectedIdentity = managed.identity
            let worker = Task.detached(priority: .userInitiated) {
                md_vault_flush(managed.raw)
            }
            let revision = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            if currentHandle()?.identity == expectedIdentity {
                let count = Int(md_vault_note_count(managed.raw))
                if revision > lastPublishedRevision {
                    lastPublishedRevision = revision
                    snapshotRevision = revision
                    noteCount = count
                    contentVersion = contentVersion.advanced()
                    notifySnapshotObservers(revision: revision)
                }
            }
            return revision
        #else
            return snapshotRevision
        #endif
    }

    /// Re-indexes one note synchronously from text held in the editor.
    ///
    /// Prefer ``enqueueUpdate(path:text:)`` on interactive typing paths so
    /// `@MainActor` never waits on indexing.
    @discardableResult
    public func update(path: String, text: String) -> VaultUpdateResult {
        #if canImport(CMarkDev)
            guard !path.isEmpty,
                path.utf8.count <= VaultBoundary.maximumPathBytes,
                text.utf8.count <= FileTree.defaultMaximumNoteBytes,
                let managed = currentHandle()
            else { return .rejected }
            let pathBytes = Array(path.utf8)
            let textBytes = Array(text.utf8)
            let rawResult = pathBytes.withUnsafeBytes { pathBuffer in
                textBytes.withUnsafeBytes { textBuffer in
                    md_vault_update(
                        managed.raw,
                        pathBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt(pathBuffer.count),
                        textBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt(textBuffer.count))
                }
            }
            switch rawResult {
            case 2:
                recordSyncRevision(for: managed)
                return .changed
            case 1:
                return .unchanged
            default:
                return .rejected
            }
        #else
            return .rejected
        #endif
    }

    /// Vault-relative path for `url`, or `nil` when it sits outside the vault.
    public func relativePath(for url: URL) -> String? {
        guard let root,
            BoundedRegularFileReader.hasLocalFileAuthority(root),
            BoundedRegularFileReader.hasLocalFileAuthority(url)
        else { return nil }
        let rootComponents = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let fileComponents = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard fileComponents.count > rootComponents.count,
              fileComponents.prefix(rootComponents.count).elementsEqual(rootComponents)
        else {
            return nil
        }
        return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
    }

    /// Absolute URL for a vault-relative path.
    public func url(for path: String) -> URL? {
        guard let root, !path.isEmpty, !path.hasPrefix("/") else { return nil }
        let candidate = root.appendingPathComponent(path).standardizedFileURL
        guard relativePath(for: candidate) != nil else { return nil }
        return candidate
    }

    // MARK: - Queries

    public func backlinks(for path: String) -> [Backlink] {
        query(path) { md_vault_snapshot_backlinks($0, $1) }
    }

    /// The links `path` points out at, in the order they appear in the note.
    ///
    /// The outbound half of ``backlinks(for:)``. Answered from the index
    /// rather than by re-parsing the open document: the index read the note
    /// when it indexed it, and a second parse of text already on screen is
    /// work in service of nothing.
    public func links(for path: String) -> [OutgoingLink] {
        query(path) { md_vault_snapshot_links($0, $1) }
    }

    public func unlinkedMentions(for path: String) -> [UnlinkedMention] {
        query(path) { md_vault_snapshot_unlinked_mentions($0, $1) }
    }

    public func outline(for path: String) -> [VaultHeading] {
        query(path) { md_vault_snapshot_outline($0, $1) }
    }

    /// Queries backlinks, unlinked mentions, and outgoing links off `@MainActor`
    /// against a single consistent immutable snapshot without acquiring a write
    /// mutex.
    public func inspectorSnapshotOffMain(for path: String) async -> InspectorSnapshot {
        #if canImport(CMarkDev)
            guard !Task.isCancelled,
                VaultBoundary.acceptsCString(
                    path, maximumBytes: VaultBoundary.maximumPathBytes),
                let managed = currentHandle()
            else { return .empty }
            let worker = Task.detached(priority: .userInitiated) { [self] in
                snapshotInspector(for: path, managed: managed)
            }
            return await withTaskCancellationHandler {
                if Task.isCancelled { worker.cancel() }
                let result = await worker.value
                return Task.isCancelled ? .empty : result
            } onCancel: {
                worker.cancel()
            }
        #else
            return .empty
        #endif
    }

    #if canImport(CMarkDev)
        private nonisolated func snapshotInspector(
            for path: String,
            managed: ManagedVaultHandle
        ) -> InspectorSnapshot {
            guard !Task.isCancelled,
                let snapshot = md_vault_snapshot(managed.raw)
            else { return .empty }
            defer { md_vault_snapshot_free(snapshot) }
            let revision = md_vault_snapshot_revision(snapshot)
            return path.withCString { pointer in
                guard !Task.isCancelled else { return .empty }
                let backlinks: [Backlink] =
                    decode(md_vault_snapshot_backlinks(snapshot, pointer)) ?? []
                guard !Task.isCancelled else { return .empty }
                let mentions: [UnlinkedMention] =
                    decode(md_vault_snapshot_unlinked_mentions(snapshot, pointer)) ?? []
                guard !Task.isCancelled else { return .empty }
                let links: [OutgoingLink] =
                    decode(md_vault_snapshot_links(snapshot, pointer)) ?? []
                return InspectorSnapshot(
                    revision: revision,
                    backlinks: backlinks,
                    unlinkedMentions: mentions,
                    outgoingLinks: links)
            }
        }
    #endif

    public func tags() -> [TagCount] {
        #if canImport(CMarkDev)
            return withSnapshot { snapshot in
                decode(md_vault_snapshot_tags(snapshot)) ?? []
            } ?? []
        #else
            return []
        #endif
    }

    public func search(_ text: String, limit: Int = 50) -> [SearchHit] {
        #if canImport(CMarkDev)
            guard limit > 0,
                VaultBoundary.acceptsCString(
                    text, maximumBytes: VaultBoundary.maximumQueryBytes)
            else { return [] }
            let boundedLimit = UInt32(min(limit, VaultBoundary.maximumSearchResults))
            return withSnapshot { snapshot in
                text.withCString {
                    decode(md_vault_snapshot_search(snapshot, $0, boundedLimit))
                } ?? []
            } ?? []
        #else
            return []
        #endif
    }

    /// Full-text search off MainActor against an immutable snapshot without
    /// acquiring any write mutex.
    public func searchOffMain(_ text: String, limit: Int = 50) async -> [SearchHit] {
        #if canImport(CMarkDev)
            guard limit > 0,
                VaultBoundary.acceptsCString(
                    text, maximumBytes: VaultBoundary.maximumQueryBytes),
                !Task.isCancelled,
                let managed = currentHandle()
            else { return [] }
            let boundedLimit = UInt32(min(limit, VaultBoundary.maximumSearchResults))
            let expectedIdentity = managed.identity
            let worker = Task.detached(priority: .userInitiated) { [self] in
                snapshotSearch(
                    text,
                    limit: boundedLimit,
                    managed: managed,
                    expectedIdentity: expectedIdentity)
            }
            return await withTaskCancellationHandler {
                if Task.isCancelled { worker.cancel() }
                let hits = await worker.value
                return Task.isCancelled ? [] : hits
            } onCancel: {
                worker.cancel()
            }
        #else
            return []
        #endif
    }

    #if canImport(CMarkDev)
        private nonisolated func snapshotSearch(
            _ text: String,
            limit: UInt32,
            managed: ManagedVaultHandle,
            expectedIdentity: UUID
        ) -> [SearchHit] {
            guard !Task.isCancelled,
                currentHandle()?.identity == expectedIdentity,
                let snapshot = md_vault_snapshot(managed.raw)
            else { return [] }
            defer { md_vault_snapshot_free(snapshot) }
            guard !Task.isCancelled else { return [] }
            return text.withCString {
                decode(md_vault_snapshot_search(snapshot, $0, limit)) as [SearchHit]?
            } ?? []
        }
    #endif

    /// Structured full-text search off the main actor, returning file-grouped
    /// line matches with UTF-16 offsets while preserving cancellation and
    /// vault identity checks.
    public func searchVaultOffMain(_ query: VaultSearchQuery) async -> VaultSearchResponse {
        #if canImport(CMarkDev)
            guard !query.query.isEmpty,
                query.query.utf8.count <= VaultBoundary.maximumQueryBytes,
                (query.pathPrefix?.utf8.count ?? 0) <= VaultBoundary.maximumPathBytes,
                (query.tag?.utf8.count ?? 0) <= VaultBoundary.maximumQueryBytes,
                (query.replaceWith?.utf8.count ?? 0) <= VaultBoundary.maximumQueryBytes,
                !Task.isCancelled
            else { return .empty }
            var boundedQuery = query
            let requestedLimit = Int(query.limit ?? UInt32(VaultBoundary.maximumSearchResults))
            guard requestedLimit > 0 else { return .empty }
            boundedQuery.limit = UInt32(min(requestedLimit, VaultBoundary.maximumSearchResults))
            guard let payload = try? JSONEncoder().encode(boundedQuery) else { return .empty }
            guard let managed = currentHandle() else { return .empty }
            let expectedIdentity = managed.identity
            let worker = Task.detached(priority: .userInitiated) { [self] in
                snapshotStructuredSearch(
                    payload: payload, managed: managed, expectedIdentity: expectedIdentity)
            }
            return await withTaskCancellationHandler {
                if Task.isCancelled { worker.cancel() }
                let response = await worker.value
                return Task.isCancelled ? .empty : response
            } onCancel: {
                worker.cancel()
            }
        #else
            return .empty
        #endif
    }

    #if canImport(CMarkDev)
        /// Runs against a private immutable snapshot: no lock is held while
        /// Rust scans the vault, and the indexing worker is never waited on.
        private nonisolated func snapshotStructuredSearch(
            payload: Data,
            managed: ManagedVaultHandle,
            expectedIdentity: UUID
        ) -> VaultSearchResponse {
            guard !Task.isCancelled,
                currentHandle()?.identity == expectedIdentity,
                let snapshot = md_vault_snapshot(managed.raw)
            else { return .empty }
            defer { md_vault_snapshot_free(snapshot) }
            return payload.withUnsafeBytes { buffer in
                Self.decodeBorrowed(
                    md_vault_snapshot_search_structured(
                        snapshot,
                        buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt(buffer.count)))
            } ?? .empty
        }
    #endif

    /// Runs a two-phase atomic cross-file replace off the main actor, on the
    /// Rust indexing worker. The vault handle identity is verified before and
    /// after, so a delayed replace can never mutate a replacement vault.
    public func replaceInVaultOffMain(_ request: VaultReplaceRequest) async throws
        -> VaultReplaceOutcome
    {
        guard !request.query.query.isEmpty,
            request.query.query.utf8.count <= VaultBoundary.maximumQueryBytes,
            request.replacement.utf8.count <= VaultBoundary.maximumQueryBytes,
            (request.query.pathPrefix?.utf8.count ?? 0) <= VaultBoundary.maximumPathBytes,
            (request.query.tag?.utf8.count ?? 0) <= VaultBoundary.maximumQueryBytes
        else {
            return VaultReplaceOutcome(
                replacedFiles: 0,
                replacedMatches: 0,
                skippedFiles: [],
                failedFiles: [],
                complete: false,
                error: "The search or replacement text exceeds the allowed size limit.")
        }
        try Task.checkCancellation()

        #if canImport(CMarkDev)
            let payload = try JSONEncoder().encode(request)
            guard let managed = currentHandle() else { throw VaultIndexError.superseded }
            let expectedIdentity = managed.identity
            let worker = Task.detached(priority: .userInitiated) { [self] in
                try lockedReplaceInVault(payload: payload, managed: managed)
            }
            let outcome = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard currentHandle()?.identity == expectedIdentity else {
                throw VaultIndexError.superseded
            }
            if outcome.replacedFiles > 0 {
                recordSyncRevision(for: managed)
            }
            return outcome
        #else
            return VaultReplaceOutcome(
                replacedFiles: 0,
                replacedMatches: 0,
                skippedFiles: [],
                failedFiles: [],
                complete: false,
                error: "Vault replace is unavailable in this build.")
        #endif
    }

    #if canImport(CMarkDev)
        private nonisolated func lockedReplaceInVault(
            payload: Data,
            managed: ManagedVaultHandle
        ) throws -> VaultReplaceOutcome {
            try Task.checkCancellation()
            return try managed.mutate {
                try Task.checkCancellation()
                let decoded: VaultReplaceOutcome? = payload.withUnsafeBytes { buffer in
                    Self.decodeBorrowed(
                        md_vault_replace(
                            managed.raw,
                            buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                            UInt(buffer.count)))
                }
                guard let decoded else {
                    return VaultReplaceOutcome(
                        replacedFiles: 0,
                        replacedMatches: 0,
                        skippedFiles: [],
                        failedFiles: [],
                        complete: false,
                        error: "The vault replace request could not be processed.")
                }
                return decoded
            }
        }
    #endif

    /// Resolves a `[[wikilink]]` target and optional `#anchor`.
    public func resolve(target: String, anchor: String? = nil) -> LinkResolution? {
        #if canImport(CMarkDev)
            guard VaultBoundary.acceptsCString(
                target, maximumBytes: VaultBoundary.maximumQueryBytes),
                VaultBoundary.acceptsOptionalCString(
                    anchor, maximumBytes: VaultBoundary.maximumQueryBytes)
            else { return nil }
            return withSnapshot { snapshot in
                resolveSnapshot(snapshot, target: target, anchor: anchor)
            } ?? nil
        #else
            return nil
        #endif
    }

    /// Resolves a Markdown destination relative to the note at `from`.
    ///
    /// Source-relative only — no vault-wide name fallback.
    public func resolve(from: String, target: String, anchor: String? = nil) -> LinkResolution? {
        #if canImport(CMarkDev)
            guard VaultBoundary.acceptsCString(
                from, maximumBytes: VaultBoundary.maximumPathBytes),
                VaultBoundary.acceptsCString(
                    target, maximumBytes: VaultBoundary.maximumQueryBytes),
                VaultBoundary.acceptsOptionalCString(
                    anchor, maximumBytes: VaultBoundary.maximumQueryBytes)
            else { return nil }
            return withSnapshot { snapshot in
                resolveFromSnapshot(snapshot, from: from, target: target, anchor: anchor)
            } ?? nil
        #else
            return nil
        #endif
    }

    private nonisolated func resolveSnapshot(
        _ snapshot: OpaquePointer, target: String, anchor: String?
    ) -> LinkResolution? {
        #if canImport(CMarkDev)
            return target.withCString { targetPointer -> LinkResolution? in
                guard let anchor else {
                    return decode(md_vault_snapshot_resolve(snapshot, targetPointer, nil))
                }
                return anchor.withCString { anchorPointer in
                    decode(md_vault_snapshot_resolve(snapshot, targetPointer, anchorPointer))
                }
            }
        #else
            return nil
        #endif
    }

    private nonisolated func resolveFromSnapshot(
        _ snapshot: OpaquePointer, from: String, target: String, anchor: String?
    ) -> LinkResolution? {
        #if canImport(CMarkDev)
            return from.withCString { fromPointer -> LinkResolution? in
                target.withCString { targetPointer -> LinkResolution? in
                    guard let anchor else {
                        return decode(
                            md_vault_snapshot_resolve_from(
                                snapshot, fromPointer, targetPointer, nil))
                    }
                    return anchor.withCString { anchorPointer in
                        decode(
                            md_vault_snapshot_resolve_from(
                                snapshot, fromPointer, targetPointer, anchorPointer))
                    }
                }
            }
        #else
            return nil
        #endif
    }

    /// Whether `path` is a note this index knows.
    ///
    /// The drag-and-drop move asks before renaming into a folder: refusing
    /// with a name beats letting the core refuse with none.
    public func contains(_ path: String) -> Bool {
        notePaths().contains(path)
    }

    /// Forgets a note whose file has left the disk.
    ///
    /// The caller owns the file operation — trashing or deleting — because
    /// only it can put up a confirmation; this owns the index, which would
    /// otherwise keep answering backlink questions about a note that is gone.
    /// Unknown paths are silently fine: a watcher racing a manual delete is
    /// the second of them.
    public func removeNote(_ path: String) {
        #if canImport(CMarkDev)
            guard VaultBoundary.acceptsCString(
                path, maximumBytes: VaultBoundary.maximumPathBytes),
                let managed = currentHandle()
            else { return }
            path.withCString { md_vault_remove(managed.raw, $0) }
            recordSyncRevision(for: managed)
        #endif
    }

    /// Brings the index back in line with the disk, once, wholesale.
    ///
    /// FSEvents is lossy around stream birth — writes racing registration can
    /// be dropped outright rather than delivered late (measured against a
    /// plain harness, not assumed) — and a vault opened moments before the
    /// watch began has a scan-to-subscribe gap besides. Whatever the cause,
    /// an event that never arrives leaves the index describing a world that
    /// no longer exists: backlinks to deleted notes, search missing new ones.
    /// One full sweep after subscribing closes every such gap at once.
    ///
    /// The walk and the reads run off the main actor; only the application of
    /// their results touches the core. Notes whose URL is in `excluding` are
    /// skipped entirely — for callers hosting editors, whose buffers are
    /// authoritative over what any file says (the same rule
    /// per-event handling follows).
    ///
    /// Reconciles with explicit traversal limits and returns coverage evidence.
    /// Missing paths are removed only after a complete inventory; a capped or
    /// unreadable walk can update what it did see, but never turns unseen into
    /// deleted.
    ///
    /// - Returns: both the number of changed notes and proof of scan coverage.
    ///   Callers must not reduce an incomplete walk to a successful empty one.
    @discardableResult
    public func reconcileWithDisk(
        excluding: Set<URL> = [], scanLimits: FileTree.ScanLimits = .standard
    ) async -> VaultReconciliationResult {
        let operationID = DiagnosticOperationID()
        guard let root else {
            let result = VaultReconciliationResult(
                changedNotes: 0,
                scan: FileTree.ScanResult(
                    files: [],
                    visitedEntries: 0,
                    discoveredFiles: 0,
                    discoveredBytes: 0,
                    selectedBytes: 0,
                    skippedSymlinks: 0,
                    unreadableDirectories: 1,
                    unreadableEntries: 0,
                    oversizedFiles: 0,
                    hitDepthLimit: false,
                    hitEntryLimit: false,
                    hitTotalByteLimit: false),
                unreadableFiles: 0,
                oversizedFilesDuringRead: 0,
                bytesRead: 0,
                hitTotalByteLimitDuringRead: false)
            lastReconciliationResult = result
            recordIncompleteReconciliation(result, operationID: operationID)
            return result
        }
        // Excluding a note grants authority to keep its in-memory text over
        // what is on disk. Validate before standardization so a hostile
        // remote-authority spelling cannot suppress the matching local path.
        let excluded = Set(excluding.compactMap {
            BoundedRegularFileReader.hasLocalFileAuthority($0)
                ? $0.standardizedFileURL.path
                : nil
        })

        // Read off the main actor. The snapshot carries bytes, not parsed
        // results, so the apply step below cannot mistake a stale read for a
        // fresh one.
        struct DiskNote: Sendable {
            let url: URL
            let text: String
        }
        let readWorker = Task.detached(priority: .utility) {
                let scan = FileTree.scanMarkdownFiles(under: root, limits: scanLimits)
                let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
                let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
                var unreadableFiles = 0
                var oversizedFilesDuringRead = 0
                var bytesRead = 0
                var hitTotalByteLimitDuringRead = false
                var snapshot: [DiskNote] = []
                snapshot.reserveCapacity(scan.files.count)
                for url in scan.files {
                    guard !Task.isCancelled else { break }
                    let standardized = url.standardizedFileURL.path
                    guard !excluded.contains(standardized) else { continue }
                    let values = try? url.resourceValues(forKeys: [
                        .isRegularFileKey, .isSymbolicLinkKey,
                    ])
                    let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                    guard values?.isRegularFile == true,
                        values?.isSymbolicLink != true,
                        resolved.hasPrefix(rootPrefix)
                    else {
                        unreadableFiles = vaultSaturatedAdd(unreadableFiles, 1)
                        continue
                    }
                    let remainingBytes = max(0, scanLimits.maxTotalBytes - bytesRead)
                    let maximumBytes = min(scanLimits.maxNoteBytes, remainingBytes)
                    switch FileTree.readUTF8File(
                        at: url, inside: root, maximumBytes: maximumBytes)
                    {
                    case .text(let text):
                        let count = text.utf8.count
                        let nextBytes = vaultSaturatedAdd(bytesRead, count)
                        guard nextBytes <= scanLimits.maxTotalBytes else {
                            hitTotalByteLimitDuringRead = true
                            continue
                        }
                        bytesRead = nextBytes
                        snapshot.append(DiskNote(url: url, text: text))
                    case .oversized:
                        if remainingBytes < scanLimits.maxNoteBytes {
                            hitTotalByteLimitDuringRead = true
                        } else {
                            oversizedFilesDuringRead = vaultSaturatedAdd(
                                oversizedFilesDuringRead, 1)
                        }
                    case .unreadable:
                        unreadableFiles = vaultSaturatedAdd(unreadableFiles, 1)
                    }
                }
                return (
                    scan,
                    snapshot,
                    unreadableFiles,
                    oversizedFilesDuringRead,
                    bytesRead,
                    hitTotalByteLimitDuringRead)
            }
        let readResult: (FileTree.ScanResult, [DiskNote], Int, Int, Int, Bool) =
            await withTaskCancellationHandler {
                await readWorker.value
            } onCancel: {
                readWorker.cancel()
            }
        let scan = readResult.0
        let snapshot = readResult.1
        var unreadableFiles = readResult.2
        let oversizedFilesDuringRead = readResult.3
        let bytesRead = readResult.4
        let hitTotalByteLimitDuringRead = readResult.5

        guard !Task.isCancelled,
            self.root?.standardizedFileURL == root.standardizedFileURL
        else {
            return VaultReconciliationResult(
                changedNotes: 0,
                scan: scan,
                unreadableFiles: max(1, unreadableFiles),
                oversizedFilesDuringRead: oversizedFilesDuringRead,
                bytesRead: bytesRead,
                hitTotalByteLimitDuringRead: hitTotalByteLimitDuringRead)
        }

        var touched = 0
        let onDisk = Set(scan.files.map(\.standardizedFileURL.path))
        #if canImport(CMarkDev)
            var batchUpdates: [VaultBatchUpdateItem] = []
            batchUpdates.reserveCapacity(snapshot.count)
            for note in snapshot {
                if let relative = relativePath(for: note.url),
                    !relative.isEmpty,
                    relative.utf8.count <= VaultBoundary.maximumPathBytes,
                    note.text.utf8.count <= FileTree.defaultMaximumNoteBytes
                {
                    batchUpdates.append(VaultBatchUpdateItem(path: relative, text: note.text))
                } else {
                    unreadableFiles = vaultSaturatedAdd(unreadableFiles, 1)
                }
            }

            // A note gone from the disk is gone from the index — but only on
            // proven absence. A read that failed for permission reasons must not
            // masquerade as a deletion.
            let scanWasComplete =
                scan.isComplete && unreadableFiles == 0 && oversizedFilesDuringRead == 0
                && !hitTotalByteLimitDuringRead
            var batchRemovals: [String] = []
            if scanWasComplete {
                for path in notePaths() {
                    guard let url = url(for: path) else { continue }
                    let absolutePath = url.standardizedFileURL.path
                    if !excluded.contains(absolutePath),
                        !onDisk.contains(absolutePath),
                        !FileManager.default.fileExists(atPath: url.path)
                    {
                        batchRemovals.append(path)
                    }
                }
            }

            if (!batchUpdates.isEmpty || !batchRemovals.isEmpty),
                let managed = currentHandle()
            {
                let expectedIdentity = managed.identity
                let updatesToApply = batchUpdates
                let removalsToApply = batchRemovals
                let applyWorker = Task.detached(priority: .utility) {
                    Self.applyReconciliationBatches(
                        managed: managed,
                        updates: updatesToApply,
                        removals: removalsToApply)
                }
                let batchOutcome = await withTaskCancellationHandler {
                    await applyWorker.value
                } onCancel: {
                    applyWorker.cancel()
                }
                touched = batchOutcome.changed
                unreadableFiles = vaultSaturatedAdd(unreadableFiles, batchOutcome.rejected)
                if currentHandle()?.identity == expectedIdentity, touched > 0 {
                    recordSyncRevision(for: managed)
                }
            }
        #else
            _ = onDisk
            _ = snapshot
        #endif
        let result = VaultReconciliationResult(
            changedNotes: touched,
            scan: scan,
            unreadableFiles: unreadableFiles,
            oversizedFilesDuringRead: oversizedFilesDuringRead,
            bytesRead: bytesRead,
            hitTotalByteLimitDuringRead: hitTotalByteLimitDuringRead)
        lastReconciliationResult = result
        if !result.isComplete {
            recordIncompleteReconciliation(result, operationID: operationID)
        }
        return result
    }

    private func recordIncompleteInitialScan(_ status: VaultInitialScanStatus) {
        diagnostics.emit(
            severity: .warning,
            subsystem: .vault,
            code: .vaultReconciliationIncomplete,
            operationID: DiagnosticOperationID(),
            metadata: DiagnosticMetadata([
                .discoveredFileCount: .integer(Int64(clamping: status.discoveredFiles)),
                .visitedEntryCount: .integer(Int64(clamping: status.visitedEntries)),
                .skippedSymlinkCount: .integer(Int64(clamping: status.skippedSymlinks)),
                .unreadableDirectoryCount: .integer(
                    Int64(clamping: status.unreadableDirectories)),
                .unreadableEntryCount: .integer(Int64(clamping: status.unreadableEntries)),
                .unreadableFileCount: .integer(Int64(clamping: status.unreadableFiles)),
                .oversizedFileCount: .integer(Int64(clamping: status.oversizedFiles)),
                .droppedCount: .integer(Int64(clamping: status.skippedFiles)),
                .hitDepthLimit: .boolean(status.hitDepthLimit),
                .hitEntryLimit: .boolean(status.hitEntryLimit),
                .truncated: .boolean(
                    status.hitEntryLimit || status.hitDepthLimit || status.hitTotalByteLimit),
            ]))
    }

    private func recordIncompleteReconciliation(
        _ result: VaultReconciliationResult,
        operationID: DiagnosticOperationID
    ) {
        diagnostics.emit(
            severity: .warning,
            subsystem: .vault,
            code: .vaultReconciliationIncomplete,
            operationID: operationID,
            metadata: DiagnosticMetadata([
                .changedCount: .integer(Int64(result.changedNotes)),
                .discoveredFileCount: .integer(Int64(result.scan.discoveredFiles)),
                .visitedEntryCount: .integer(Int64(result.scan.visitedEntries)),
                .skippedSymlinkCount: .integer(Int64(result.scan.skippedSymlinks)),
                .unreadableDirectoryCount: .integer(
                    Int64(result.scan.unreadableDirectories)),
                .unreadableEntryCount: .integer(Int64(result.scan.unreadableEntries)),
                .unreadableFileCount: .integer(Int64(result.unreadableFiles)),
                .oversizedFileCount: .integer(Int64(result.oversizedFiles)),
                .hitDepthLimit: .boolean(result.scan.hitDepthLimit),
                .hitEntryLimit: .boolean(result.scan.hitEntryLimit),
            ]))
    }

    #if canImport(CMarkDev)
        /// Submits reconciliation updates and removals to Rust's background
        /// worker in bounded JSON chunks so `@MainActor` is never blocked and
        /// large vaults stay under `VAULT_MAX_BATCH_BYTES`.
        private nonisolated static func applyReconciliationBatches(
            managed: ManagedVaultHandle,
            updates: [VaultBatchUpdateItem],
            removals: [String]
        ) -> (changed: Int, rejected: Int) {
            var totalChanged = 0
            var totalRejected = 0
            var chunkUpdates: [VaultBatchUpdateItem] = []
            var chunkBytes = 0

            func flushChunk(includeRemovals: [String]) {
                guard !Task.isCancelled, !chunkUpdates.isEmpty || !includeRemovals.isEmpty else {
                    return
                }
                let payload = VaultBatchPayload(
                    updates: chunkUpdates,
                    removals: includeRemovals)
                chunkUpdates.removeAll(keepingCapacity: true)
                chunkBytes = 0
                guard let encoded = try? JSONEncoder().encode(payload) else {
                    totalRejected = vaultSaturatedAdd(totalRejected, payload.updates.count)
                    return
                }
                var changed: UInt32 = 0
                let accepted = encoded.withUnsafeBytes { buffer in
                    md_vault_apply_batch(
                        managed.raw,
                        buffer.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        UInt(buffer.count),
                        &changed)
                }
                if accepted {
                    totalChanged = vaultSaturatedAdd(totalChanged, Int(changed))
                } else {
                    totalRejected = vaultSaturatedAdd(totalRejected, payload.updates.count)
                }
            }

            for item in updates {
                let itemBytes = item.path.utf8.count + item.text.utf8.count + 64
                if !chunkUpdates.isEmpty
                    && chunkBytes + itemBytes > VaultBoundary.maximumBatchChunkBytes
                {
                    flushChunk(includeRemovals: [])
                }
                chunkUpdates.append(item)
                chunkBytes = vaultSaturatedAdd(chunkBytes, itemBytes)
            }
            flushChunk(includeRemovals: removals)
            return (totalChanged, totalRejected)
        }
    #endif

    /// Moves a note and rewrites every link that resolved to it.
    ///
    /// - Returns: how many notes and individual links were rewritten, or
    ///   `nil` when the move was refused (unknown source, destination taken,
    ///   file error). `nil` means nothing happened on disk either. A non-nil
    ///   result whose ``RenameOutcome/isComplete`` is false means the source
    ///   moved but one or more link rewrites failed and must be surfaced.
    public func renameNote(from: String, to: String) -> RenameOutcome? {
        #if canImport(CMarkDev)
            guard VaultBoundary.acceptsCString(
                from, maximumBytes: VaultBoundary.maximumPathBytes),
                VaultBoundary.acceptsCString(
                    to, maximumBytes: VaultBoundary.maximumPathBytes),
                let managed = currentHandle()
            else { return nil }
            let payload: RenameOutcomePayload? = try? managed.mutate {
                from.withCString { fromPointer in
                    to.withCString { toPointer in
                        decode(md_vault_rename(managed.raw, fromPointer, toPointer))
                    }
                }
            } ?? nil
            guard let payload else { return nil }
            recordSyncRevision(for: managed)
            return RenameOutcome(
                rewrittenNotes: Int(payload.rewritten_notes),
                rewrittenLinks: Int(payload.rewritten_links),
                failedRewrites: Int(payload.failed_rewrites),
                isComplete: payload.complete)
        #else
            return nil
        #endif
    }

    /// Runs the Rust file move/link rewrite away from MainActor. The exact
    /// handle identity is checked before and after the mutation, so a delayed
    /// rename can never land on a newly opened vault instance.
    public func renameNoteOffMain(from: String, to: String) async throws -> RenameOutcome {
        guard VaultBoundary.acceptsCString(
            from, maximumBytes: VaultBoundary.maximumPathBytes),
            VaultBoundary.acceptsCString(
                to, maximumBytes: VaultBoundary.maximumPathBytes)
        else { throw VaultIndexError.renameRefused }
        try Task.checkCancellation()

        #if canImport(CMarkDev)
            guard let managed = currentHandle() else {
                throw VaultIndexError.renameRefused
            }
            let expectedIdentity = managed.identity
            let worker = Task.detached(priority: .userInitiated) { [self] in
                try renameOffMain(
                    from: from,
                    to: to,
                    managed: managed)
            }
            let outcome = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }

            // Cancellation after `md_vault_rename` began cannot undo its disk
            // effect. Return and settle that exact result instead of reporting
            // cancellation and inviting a duplicate retry.
            guard currentHandle()?.identity == expectedIdentity else {
                throw VaultIndexError.superseded
            }
            recordSyncRevision(for: managed)
            return outcome
        #else
            throw VaultIndexError.renameRefused
        #endif
    }

    #if canImport(CMarkDev)
        private nonisolated func renameOffMain(
            from: String,
            to: String,
            managed: ManagedVaultHandle
        ) throws -> RenameOutcome {
            try managed.mutate {
                guard !Task.isCancelled else { throw CancellationError() }
                let payload: RenameOutcomePayload? = from.withCString { fromPointer in
                    to.withCString { toPointer in
                        Self.decodeBorrowed(
                            md_vault_rename(managed.raw, fromPointer, toPointer))
                    }
                }
                guard let payload else { throw VaultIndexError.renameRefused }
                return RenameOutcome(
                    rewrittenNotes: Int(payload.rewritten_notes),
                    rewrittenLinks: Int(payload.rewritten_links),
                    failedRewrites: Int(payload.failed_rewrites),
                    isComplete: payload.complete)
            }
        }
    #endif

    /// Moves a directory and rewrites every link affected by the move.
    public func renameDirectory(from: String, to: String) -> RenameOutcome? {
        #if canImport(CMarkDev)
            guard VaultBoundary.acceptsCString(
                from, maximumBytes: VaultBoundary.maximumPathBytes),
                VaultBoundary.acceptsCString(
                    to, maximumBytes: VaultBoundary.maximumPathBytes),
                let managed = currentHandle()
            else { return nil }
            let payload: RenameOutcomePayload? = try? managed.mutate {
                from.withCString { fromPointer in
                    to.withCString { toPointer in
                        decode(md_vault_rename_directory(managed.raw, fromPointer, toPointer))
                    }
                }
            } ?? nil
            guard let payload else { return nil }
            recordSyncRevision(for: managed)
            return RenameOutcome(
                rewrittenNotes: Int(payload.rewritten_notes),
                rewrittenLinks: Int(payload.rewritten_links),
                failedRewrites: Int(payload.failed_rewrites),
                isComplete: payload.complete)
        #else
            return nil
        #endif
    }

    /// Runs the Rust directory move and descendant link rewrite away from
    /// MainActor. The exact handle identity is checked before and after the
    /// mutation, so a delayed rename can never land on a newly opened vault.
    public func renameDirectoryOffMain(from: String, to: String) async throws -> RenameOutcome {
        guard VaultBoundary.acceptsCString(
            from, maximumBytes: VaultBoundary.maximumPathBytes),
            VaultBoundary.acceptsCString(
                to, maximumBytes: VaultBoundary.maximumPathBytes)
        else { throw VaultIndexError.renameRefused }
        try Task.checkCancellation()

        #if canImport(CMarkDev)
            guard let managed = currentHandle() else {
                throw VaultIndexError.renameRefused
            }
            let expectedIdentity = managed.identity
            let worker = Task.detached(priority: .userInitiated) { [self] in
                try renameDirectoryOffMain(
                    from: from,
                    to: to,
                    managed: managed)
            }
            let outcome = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard currentHandle()?.identity == expectedIdentity else {
                throw VaultIndexError.superseded
            }
            recordSyncRevision(for: managed)
            return outcome
        #else
            throw VaultIndexError.renameRefused
        #endif
    }

    #if canImport(CMarkDev)
        private nonisolated func renameDirectoryOffMain(
            from: String,
            to: String,
            managed: ManagedVaultHandle
        ) throws -> RenameOutcome {
            try managed.mutate {
                guard !Task.isCancelled else { throw CancellationError() }
                let payload: RenameOutcomePayload? = from.withCString { fromPointer in
                    to.withCString { toPointer in
                        Self.decodeBorrowed(
                            md_vault_rename_directory(managed.raw, fromPointer, toPointer))
                    }
                }
                guard let payload else { throw VaultIndexError.renameRefused }
                return RenameOutcome(
                    rewrittenNotes: Int(payload.rewritten_notes),
                    rewrittenLinks: Int(payload.rewritten_links),
                    failedRewrites: Int(payload.failed_rewrites),
                    isComplete: payload.complete)
            }
        }
    #endif

    /// The laid-out graph, computed off the main actor against an immutable
    /// structurally-shared snapshot (`md_vault_snapshot`) without cloning the
    /// vault or acquiring any write mutex.
    public func graphOffMain(
        focus: String? = nil,
        depth: Int = 2,
        tag: String? = nil,
        folder: String? = nil
    ) async -> VaultGraph {
        guard !Task.isCancelled else { return .empty }
        let worker = Task.detached(priority: .userInitiated) { [self] in
            snapshotGraph(focus: focus, depth: depth, tag: tag, folder: folder)
        }
        return await withTaskCancellationHandler {
            if Task.isCancelled { worker.cancel() }
            let result = await worker.value
            return Task.isCancelled ? .empty : result
        } onCancel: {
            worker.cancel()
        }
    }

    /// Synchronous graph query against the latest immutable snapshot.
    ///
    /// Kept for tests and synchronous callers; UI code should prefer
    /// ``graphOffMain``.
    public func graph(
        focus: String? = nil,
        depth: Int = 2,
        tag: String? = nil,
        folder: String? = nil
    ) -> VaultGraph {
        snapshotGraph(focus: focus, depth: depth, tag: tag, folder: folder)
    }

    /// Graph layout against an immutable `MDVaultSnapshotHandle`.
    nonisolated private func snapshotGraph(
        focus: String?,
        depth: Int,
        tag: String?,
        folder: String?
    ) -> VaultGraph {
        #if canImport(CMarkDev)
            guard !Task.isCancelled,
                VaultBoundary.acceptsOptionalCString(
                    focus, maximumBytes: VaultBoundary.maximumQueryBytes),
                VaultBoundary.acceptsOptionalCString(
                    tag, maximumBytes: VaultBoundary.maximumQueryBytes),
                VaultBoundary.acceptsOptionalCString(
                    folder, maximumBytes: VaultBoundary.maximumPathBytes),
                let managed = currentHandle(),
                let snapshot = md_vault_snapshot(managed.raw)
            else { return .empty }
            defer { md_vault_snapshot_free(snapshot) }
            guard !Task.isCancelled else { return .empty }

            let bounded = UInt32(max(0, min(depth, 16)))
            let graph: VaultGraph = withOptionalCString(focus) { focusPointer in
                withOptionalCString(tag) { tagPointer in
                    withOptionalCString(folder) { folderPointer in
                        decode(
                            md_vault_snapshot_graph(
                                snapshot, focusPointer, bounded, tagPointer, folderPointer))
                            ?? .empty
                    }
                }
            }
            return Task.isCancelled ? .empty : graph
        #else
            return .empty
        #endif
    }

    /// Every note path, for the palette and link autocomplete.
    public func notePaths() -> [String] {
        #if canImport(CMarkDev)
            return withSnapshot { snapshot in
                decode(md_vault_snapshot_note_paths(snapshot)) ?? []
            } ?? []
        #else
            return []
        #endif
    }

    // MARK: - Decoding

    #if canImport(CMarkDev)
        private nonisolated func withSnapshot<Result>(
            _ body: (OpaquePointer) -> Result
        ) -> Result? {
            guard let managed = currentHandle(),
                let snapshot = md_vault_snapshot(managed.raw)
            else { return nil }
            defer { md_vault_snapshot_free(snapshot) }
            return body(snapshot)
        }

        private func query<T: Decodable>(
            _ path: String,
            _ call: (OpaquePointer, UnsafePointer<CChar>) -> UnsafePointer<CChar>?
        ) -> [T] {
            guard VaultBoundary.acceptsCString(
                path, maximumBytes: VaultBoundary.maximumPathBytes)
            else { return [] }
            return withSnapshot { snapshot in
                path.withCString { pointer -> [T]? in
                    decode(call(snapshot, pointer))
                } ?? []
            } ?? []
        }

        /// Runs `body` with a C string for `value`, or with null when it is
        /// absent or empty.
        ///
        /// The pointer is only valid for the duration of `body` — returning it
        /// would hand back memory that has already been freed, which is why
        /// the graph query nests three of these rather than calling a helper
        /// that returns pointers.
        private nonisolated func withOptionalCString<Result>(
            _ value: String?,
            _ body: (UnsafePointer<CChar>?) -> Result
        ) -> Result {
            guard let value, !value.isEmpty else { return body(nil) }
            return value.withCString { body($0) }
        }

        /// Decodes a borrowed C string.
        ///
        /// The pointer belongs to the Rust handle and is only valid until the
        /// next query on it, so it is decoded immediately and never stored.
        private nonisolated func decode<T: Decodable>(_ pointer: UnsafePointer<CChar>?) -> T? {
            guard let pointer else { return nil }
            let json = String(cString: pointer)
            guard let data = json.data(using: .utf8) else { return nil }
            // JSONDecoder does not document concurrent-use safety. Queries
            // can decode simultaneously against independent cloned handles,
            // so each decode owns its mutable decoder state.
            return try? JSONDecoder().decode(T.self, from: data)
        }
    #else
        private func query<T: Decodable>(_ path: String, _ call: (Never, Never) -> Never?) -> [T] {
            []
        }
    #endif
}

/// Sendability is earned by reference-counted handle ownership and Rust's
/// lock-free immutable snapshot architecture: ``handleLock`` only guards
/// swapping the ``ManagedVaultHandle`` reference, read queries execute
/// concurrently against private `MDVaultSnapshotHandle`s without a write lock,
/// and all mutable UI state (`root`, `noteCount`, `snapshotRevision`) stays
/// `@MainActor`-isolated.
extension VaultIndex: @unchecked Sendable {}

/// A request to scroll an editor to a UTF-16 offset.
///
/// Carries a fresh identity each time so that revealing the *same* offset
/// twice still registers as a new request — clicking one outline row
/// repeatedly should keep working, which an offset-only value would not.
public struct RevealRequest: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let offset: Int

    public init(offset: Int) {
        self.id = UUID()
        self.offset = offset
    }
}

extension VaultIndex {
    /// Test seam: called as a vault handle is released, with whether that is
    /// happening on the main thread. Releasing joins Rust's indexing worker.
    nonisolated(unsafe) static var handleReleasedForTesting: (@Sendable (Bool) -> Void)?

    /// Test seam: called after a vault mutation has been admitted and just
    /// before it reaches the Rust core.
    nonisolated(unsafe) static var mutationWillReachCoreForTesting: (@Sendable () -> Void)?
}
