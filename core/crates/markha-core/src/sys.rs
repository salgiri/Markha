//! The only `unsafe` in the crate: two libc calls with no Rust equivalent.

/// Ask a process to stop (SIGTERM), letting rclone release its lock and
/// finish writing listings.
#[cfg(unix)]
#[allow(unsafe_code)]
pub fn send_sigterm(pid: u32) {
    let Ok(pid) = i32::try_from(pid) else { return };
    // SAFETY: kill(2) takes plain integers and has no memory-safety
    // preconditions; a stale pid only yields ESRCH.
    unsafe {
        libc::kill(pid, libc::SIGTERM);
    }
}

/// Whether a process with this id exists. Errs on the side of "alive": only a
/// definite "no such process" counts as dead, because deleting a live lock is
/// how two bisyncs destroyed a baseline in August 2026.
#[cfg(unix)]
#[allow(unsafe_code)]
pub fn process_exists(pid: u32) -> bool {
    let Ok(pid) = i32::try_from(pid) else { return true };
    if pid <= 0 {
        return true;
    }
    // SAFETY: signal 0 performs only the existence and permission check.
    let rc = unsafe { libc::kill(pid, 0) };
    rc == 0 || std::io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

/// Not yet implemented off Unix: assume alive, so no lock is ever removed.
#[cfg(not(unix))]
pub fn process_exists(_pid: u32) -> bool {
    true
}
