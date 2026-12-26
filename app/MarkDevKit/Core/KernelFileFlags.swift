//
//  KernelFileFlags.swift
//  MarkDevKit
//
//  The path-lookup flags macOS 26 added, left out on macOS 15.
//

import Darwin

/// `AT_RESOLVE_BENEATH`, `RENAME_RESOLVE_BENEATH` and `O_UNIQUE` exist from
/// macOS 26. The SDK does not mark them so, and the compiler cannot warn.
///
/// macOS 15 answers the first two with `EINVAL`, which failed every open and
/// every save. Leaving them out is safe where the name is a single component
/// looked up in a held directory without following links, as a
/// ``FileComponent`` is: such a name has no way out of its directory. They
/// are a second lock on newer systems, not the only one.
///
/// `openat` cannot be relied on for `O_UNIQUE` there: macOS 15.8 refuses a file
/// with a second link, but with `EACCES`, as if it were not readable. A caller
/// that must tell the two apart counts the links. See ``opensOnlyUniqueLinks``.
enum KernelFileFlags {
    /// Whether `O_UNIQUE` refuses a file that has another hard link, and says
    /// so with `ENOTCAPABLE`.
    static var opensOnlyUniqueLinks: Bool {
        if #available(macOS 26.0, *) { true } else { false }
    }

    /// `flags` for `fstatat`, less what this system does not know.
    static func status(_ flags: Int32) -> Int32 {
        if #available(macOS 26.0, *) { flags } else { flags & ~AT_RESOLVE_BENEATH }
    }

    /// `flags` for `renameatx_np`, less what this system does not know.
    static func rename(_ flags: UInt32) -> UInt32 {
        if #available(macOS 26.0, *) {
            flags
        } else {
            flags & ~UInt32(RENAME_RESOLVE_BENEATH)
        }
    }
}
