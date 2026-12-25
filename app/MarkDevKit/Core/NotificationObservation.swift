//
//  NotificationObservation.swift
//  MarkDevKit
//
//  A notification observer that is removed when its owner lets go of it.
//

import Foundation

/// Holds one block observer of the default centre, and removes it on release.
///
/// So that a main-actor type needs no `isolated deinit` to clean up. On macOS 15
/// the Swift runtime's stand-in for that feature aborts the process with
/// "pointer being freed was not allocated". Any thread may remove an observer,
/// so this one can be released anywhere.
public final class NotificationObservation: @unchecked Sendable {
    private let token: any NSObjectProtocol

    public init(_ token: any NSObjectProtocol) {
        self.token = token
    }

    deinit {
        NotificationCenter.default.removeObserver(token)
    }
}
