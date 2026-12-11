//! Symlink-safe, TOCTOU-resistant filesystem primitives for vault scanning and
//! atomic snapshot application.
//!
//! On Unix (macOS/Linux), every directory listing (`fdopendir` with `fstatat`),
//! traversal (`openat(O_NOFOLLOW | O_DIRECTORY)`), read (`O_NOFOLLOW | O_NONBLOCK`
//! with `take(cap + 1)`), atomic write (`O_CREAT | O_EXCL | O_NOFOLLOW`, `fsync`,
//! and `renameat`), and delete (`fstatat(AT_SYMLINK_NOFOLLOW)` with `unlinkat`)
//! operates exclusively relative to verified directory file descriptors.
//!
//! Non-Unix platforms fail closed rather than falling back to TOCTOU-vulnerable
//! check-then-use path operations.

use crate::error::{Result, SyncError};
use std::path::Path;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryKind {
    File,
    Dir,
    Symlink,
    Other,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirEntryInfo {
    pub name: String,
    pub kind: EntryKind,
}

#[cfg(unix)]
mod unix_impl {
    use super::*;
    use std::ffi::{CStr, CString};
    use std::fs::File;
    use std::io::{self, Read, Write};
    use std::os::fd::{AsRawFd, FromRawFd, IntoRawFd, OwnedFd};

    pub struct DirHandle {
        fd: OwnedFd,
    }

    fn c_segment(seg: &str) -> Result<CString> {
        if seg.is_empty() || seg == "." || seg == ".." || seg.contains('/') || seg.contains('\0') {
            return Err(SyncError::PathTraversal(seg.to_string()));
        }
        CString::new(seg).map_err(|_| SyncError::PathTraversal(seg.to_string()))
    }

    fn map_nofollow_err(err: io::Error, path_hint: &str) -> SyncError {
        if matches!(err.raw_os_error(), Some(libc::ELOOP) | Some(libc::ENOTDIR)) {
            return SyncError::SymlinkRejected(path_hint.to_string());
        }
        SyncError::Io(err)
    }

    impl DirHandle {
        pub fn open_root(root: &Path) -> Result<Self> {
            let c_path = CString::new(root.as_os_str().as_encoded_bytes())
                .map_err(|_| SyncError::PathTraversal(root.display().to_string()))?;
            let raw = unsafe {
                libc::open(
                    c_path.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if raw < 0 {
                return Err(map_nofollow_err(
                    io::Error::last_os_error(),
                    &root.display().to_string(),
                ));
            }
            let fd = unsafe { OwnedFd::from_raw_fd(raw) };
            Ok(Self { fd })
        }

        pub fn open_subdir(&self, seg: &str, create_missing: bool) -> Result<Self> {
            let c_seg = c_segment(seg)?;
            let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
            let raw = unsafe { libc::openat(self.fd.as_raw_fd(), c_seg.as_ptr(), flags) };
            if raw >= 0 {
                return Ok(Self {
                    fd: unsafe { OwnedFd::from_raw_fd(raw) },
                });
            }
            let err = io::Error::last_os_error();
            if create_missing && err.kind() == io::ErrorKind::NotFound {
                let mk = unsafe { libc::mkdirat(self.fd.as_raw_fd(), c_seg.as_ptr(), 0o755) };
                if mk < 0 {
                    let mk_err = io::Error::last_os_error();
                    if mk_err.kind() != io::ErrorKind::AlreadyExists {
                        return Err(SyncError::Io(mk_err));
                    }
                }
                let raw2 = unsafe { libc::openat(self.fd.as_raw_fd(), c_seg.as_ptr(), flags) };
                if raw2 < 0 {
                    return Err(map_nofollow_err(io::Error::last_os_error(), seg));
                }
                return Ok(Self {
                    fd: unsafe { OwnedFd::from_raw_fd(raw2) },
                });
            }
            Err(map_nofollow_err(err, seg))
        }

        pub fn walk_subdirs(&self, segments: &[&str], create_missing: bool) -> Result<Self> {
            let mut cur = self.try_clone()?;
            for seg in segments {
                cur = cur.open_subdir(seg, create_missing)?;
            }
            Ok(cur)
        }

        fn try_clone(&self) -> Result<Self> {
            let dup = unsafe { libc::fcntl(self.fd.as_raw_fd(), libc::F_DUPFD_CLOEXEC, 0) };
            if dup < 0 {
                return Err(SyncError::Io(io::Error::last_os_error()));
            }
            Ok(Self {
                fd: unsafe { OwnedFd::from_raw_fd(dup) },
            })
        }

        /// Lists entries directly from this verified `dirfd` using `fdopendir` +
        /// `fstatat(AT_SYMLINK_NOFOLLOW)` so directory enumeration and file reads
        /// can never disagree via a concurrent path swap.
        pub fn list_entries(&self) -> Result<Vec<DirEntryInfo>> {
            // Re-open "." via openat so the new fd has a fresh directory offset for fdopendir.
            let dot = CString::new(".").unwrap();
            let raw = unsafe {
                libc::openat(
                    self.fd.as_raw_fd(),
                    dot.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if raw < 0 {
                return Err(SyncError::Io(io::Error::last_os_error()));
            }
            let owned = unsafe { OwnedFd::from_raw_fd(raw) };
            let dir_ptr = unsafe { libc::fdopendir(owned.into_raw_fd()) };
            if dir_ptr.is_null() {
                return Err(SyncError::Io(io::Error::last_os_error()));
            }
            struct DirGuard(*mut libc::DIR);
            impl Drop for DirGuard {
                fn drop(&mut self) {
                    unsafe {
                        libc::closedir(self.0);
                    }
                }
            }
            let _guard = DirGuard(dir_ptr);

            let mut entries = Vec::new();
            loop {
                // Clear errno before readdir to distinguish EOF from error.
                unsafe {
                    set_errno_zero();
                }
                let ent = unsafe { libc::readdir(dir_ptr) };
                if ent.is_null() {
                    let err = io::Error::last_os_error();
                    if err.raw_os_error().unwrap_or(0) != 0 {
                        return Err(SyncError::Io(err));
                    }
                    break;
                }
                let c_name = unsafe { CStr::from_ptr((*ent).d_name.as_ptr()) };
                let name = match c_name.to_str() {
                    Ok(s) => s,
                    Err(_) => {
                        return Err(SyncError::PathTraversal(
                            c_name.to_string_lossy().into_owned(),
                        ));
                    }
                };
                if name == "." || name == ".." {
                    continue;
                }
                let mut st: libc::stat = unsafe { std::mem::zeroed() };
                let rc = unsafe {
                    libc::fstatat(
                        self.fd.as_raw_fd(),
                        c_name.as_ptr(),
                        &mut st,
                        libc::AT_SYMLINK_NOFOLLOW,
                    )
                };
                if rc < 0 {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::NotFound {
                        continue;
                    }
                    return Err(SyncError::Io(err));
                }
                let kind = match st.st_mode & libc::S_IFMT {
                    libc::S_IFREG => EntryKind::File,
                    libc::S_IFDIR => EntryKind::Dir,
                    libc::S_IFLNK => EntryKind::Symlink,
                    _ => EntryKind::Other,
                };
                entries.push(DirEntryInfo {
                    name: name.to_string(),
                    kind,
                });
            }
            entries.sort_by(|a, b| a.name.cmp(&b.name));
            Ok(entries)
        }

        /// Reads a regular file with `O_NOFOLLOW | O_NONBLOCK`, verifying `S_ISREG`
        /// (preventing FIFO blocking) and capping reads via `take(max_bytes + 1)`.
        pub fn read_file_capped(&self, name: &str, max_bytes: usize) -> Result<Option<Vec<u8>>> {
            let c_seg = c_segment(name)?;
            let raw = unsafe {
                libc::openat(
                    self.fd.as_raw_fd(),
                    c_seg.as_ptr(),
                    libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
                )
            };
            if raw < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::NotFound {
                    return Ok(None);
                }
                return Err(map_nofollow_err(err, name));
            }
            let file = unsafe { File::from_raw_fd(raw) };
            let meta = file.metadata()?;
            if !meta.file_type().is_file() {
                return Err(SyncError::SymlinkRejected(name.to_string()));
            }
            let mut buf = Vec::new();
            let limit_plus_one = (max_bytes as u64).saturating_add(1);
            file.take(limit_plus_one).read_to_end(&mut buf)?;
            if buf.len() > max_bytes {
                return Err(SyncError::SizeCapExceeded {
                    limit: max_bytes,
                    actual: buf.len(),
                });
            }
            Ok(Some(buf))
        }

        /// Checks that `name` (if present) is NOT a symlink, preserves its mode if
        /// existing (else 0o644), writes `bytes` into an `O_CREAT | O_EXCL | O_NOFOLLOW`
        /// temp file, `fsync`s, and atomically replaces via `renameat`.
        pub fn write_file_atomic(&self, name: &str, bytes: &[u8]) -> Result<()> {
            let c_target = c_segment(name)?;
            let mut st: libc::stat = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                libc::fstatat(
                    self.fd.as_raw_fd(),
                    c_target.as_ptr(),
                    &mut st,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            };
            let target_mode: libc::c_uint = if rc == 0 {
                let mode = st.st_mode & libc::S_IFMT;
                if mode == libc::S_IFLNK || mode != libc::S_IFREG {
                    return Err(SyncError::SymlinkRejected(name.to_string()));
                }
                libc::c_uint::from(st.st_mode & 0o777)
            } else {
                let err = io::Error::last_os_error();
                if err.kind() != io::ErrorKind::NotFound {
                    return Err(SyncError::Io(err));
                }
                0o644
            };

            let mut nonce = [0u8; 8];
            getrandom::fill(&mut nonce).map_err(|_| SyncError::RandomFailed)?;
            let tmp_name = format!(".mdvs-tmp-{:016x}", u64::from_be_bytes(nonce));
            let c_tmp = c_segment(&tmp_name)?;
            let raw = unsafe {
                libc::openat(
                    self.fd.as_raw_fd(),
                    c_tmp.as_ptr(),
                    libc::O_WRONLY
                        | libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    target_mode,
                )
            };
            if raw < 0 {
                return Err(SyncError::Io(io::Error::last_os_error()));
            }
            let mut file = unsafe { File::from_raw_fd(raw) };
            let write_res = (|| -> io::Result<()> {
                file.write_all(bytes)?;
                file.sync_all()?;
                Ok(())
            })();
            drop(file);
            if let Err(err) = write_res {
                unsafe {
                    libc::unlinkat(self.fd.as_raw_fd(), c_tmp.as_ptr(), 0);
                }
                return Err(SyncError::Io(err));
            }
            let ren = unsafe {
                libc::renameat(
                    self.fd.as_raw_fd(),
                    c_tmp.as_ptr(),
                    self.fd.as_raw_fd(),
                    c_target.as_ptr(),
                )
            };
            if ren < 0 {
                let err = io::Error::last_os_error();
                unsafe {
                    libc::unlinkat(self.fd.as_raw_fd(), c_tmp.as_ptr(), 0);
                }
                return Err(SyncError::Io(err));
            }
            Ok(())
        }

        /// Writes a brand-new file exclusively (`O_CREAT | O_EXCL | O_NOFOLLOW`).
        /// Returns `Ok(false)` on `AlreadyExists` without touching the existing file.
        pub fn write_file_create_new(&self, name: &str, bytes: &[u8]) -> Result<bool> {
            let c_target = c_segment(name)?;
            let raw = unsafe {
                libc::openat(
                    self.fd.as_raw_fd(),
                    c_target.as_ptr(),
                    libc::O_WRONLY
                        | libc::O_CREAT
                        | libc::O_EXCL
                        | libc::O_NOFOLLOW
                        | libc::O_CLOEXEC,
                    0o644 as libc::c_uint,
                )
            };
            if raw < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::AlreadyExists {
                    return Ok(false);
                }
                return Err(map_nofollow_err(err, name));
            }
            let mut file = unsafe { File::from_raw_fd(raw) };
            if let Err(err) = file.write_all(bytes).and_then(|()| file.sync_all()) {
                drop(file);
                unsafe {
                    libc::unlinkat(self.fd.as_raw_fd(), c_target.as_ptr(), 0);
                }
                return Err(SyncError::Io(err));
            }
            Ok(true)
        }

        /// Unlinks `name` only after verifying via `fstatat(AT_SYMLINK_NOFOLLOW)`
        /// that it is a regular file (never a symlink or directory).
        pub fn unlink_regular_file(&self, name: &str) -> Result<bool> {
            let c_target = c_segment(name)?;
            let mut st: libc::stat = unsafe { std::mem::zeroed() };
            let rc = unsafe {
                libc::fstatat(
                    self.fd.as_raw_fd(),
                    c_target.as_ptr(),
                    &mut st,
                    libc::AT_SYMLINK_NOFOLLOW,
                )
            };
            if rc < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::NotFound {
                    return Ok(false);
                }
                return Err(SyncError::Io(err));
            }
            let mode = st.st_mode & libc::S_IFMT;
            if mode == libc::S_IFLNK || mode != libc::S_IFREG {
                return Err(SyncError::SymlinkRejected(name.to_string()));
            }
            let urc = unsafe { libc::unlinkat(self.fd.as_raw_fd(), c_target.as_ptr(), 0) };
            if urc < 0 {
                let err = io::Error::last_os_error();
                if err.kind() == io::ErrorKind::NotFound {
                    return Ok(false);
                }
                return Err(SyncError::Io(err));
            }
            Ok(true)
        }
    }

    #[cfg(any(target_os = "macos", target_os = "ios", target_os = "freebsd"))]
    unsafe fn set_errno_zero() {
        *libc::__error() = 0;
    }

    #[cfg(any(target_os = "linux", target_os = "android"))]
    unsafe fn set_errno_zero() {
        *libc::__errno_location() = 0;
    }
}

#[cfg(unix)]
pub use unix_impl::DirHandle;

#[cfg(not(unix))]
mod unsupported_impl {
    use super::*;

    /// Non-Unix targets fail closed rather than silently running TOCTOU-vulnerable
    /// path-based check-then-use operations.
    pub struct DirHandle;

    impl DirHandle {
        pub fn open_root(_root: &Path) -> Result<Self> {
            Err(SyncError::InvalidInput(
                "TOCTOU-safe dirfd vault sync is currently supported on Unix targets only",
            ))
        }

        pub fn walk_subdirs(&self, _segments: &[&str], _create_missing: bool) -> Result<Self> {
            Err(SyncError::InvalidInput("unsupported platform"))
        }

        pub fn list_entries(&self) -> Result<Vec<DirEntryInfo>> {
            Err(SyncError::InvalidInput("unsupported platform"))
        }

        pub fn read_file_capped(&self, _name: &str, _max_bytes: usize) -> Result<Option<Vec<u8>>> {
            Err(SyncError::InvalidInput("unsupported platform"))
        }

        pub fn write_file_atomic(&self, _name: &str, _bytes: &[u8]) -> Result<()> {
            Err(SyncError::InvalidInput("unsupported platform"))
        }

        pub fn write_file_create_new(&self, _name: &str, _bytes: &[u8]) -> Result<bool> {
            Err(SyncError::InvalidInput("unsupported platform"))
        }

        pub fn unlink_regular_file(&self, _name: &str) -> Result<bool> {
            Err(SyncError::InvalidInput("unsupported platform"))
        }
    }
}

#[cfg(not(unix))]
pub use unsupported_impl::DirHandle;
