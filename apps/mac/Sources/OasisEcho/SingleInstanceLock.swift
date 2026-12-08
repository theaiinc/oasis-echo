import Foundation

/// Ensures only one OasisEcho process runs per user, whichever binary it is
/// (the installed .app, `apps/mac/OasisEcho.app`, or a `.build/debug`
/// executable). Bundle-ID checks via NSRunningApplication miss the bare
/// debug binary, which has no bundle, so this uses a lock file instead.
///
/// Why this exists: after a crash/reboot, Terminal.app restores windows
/// that were running the debug binary and RE-EXECUTES it, so the Mac came
/// back with four OasisEcho processes all fighting over the mic, the
/// global hotkeys, and the local API server.
///
/// `flock` is held by the kernel for the life of the file descriptor, so a
/// crashed or SIGKILLed instance releases it automatically — there is no
/// stale-lock case to clean up.
enum SingleInstanceLock {
    private static var fd: Int32 = -1

    /// Returns true if this process now holds the lock (or already did).
    static func acquire() -> Bool {
        if fd >= 0 { return true }
        let dir = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OasisEcho", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("instance.lock").path

        let handle = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        // Can't even open the lock file: don't block launch over it.
        guard handle >= 0 else { return true }
        guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
            close(handle)
            return false
        }
        ftruncate(handle, 0)
        let pid = "\(getpid())\n"
        _ = pid.withCString { write(handle, $0, strlen($0)) }
        fd = handle
        return true
    }

    /// PID recorded by the instance currently holding the lock, if readable.
    static func holderPID() -> String? {
        let url = FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OasisEcho/instance.lock")
        return (try? String(contentsOf: url, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
