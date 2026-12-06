import Foundation

/// Single-instance guard.
///
/// The app polls the CLI and persists lifecycle events to shared files, so
/// two running instances would double the CLI load and write duplicate
/// events (e.g. `--panel-test` launched while the menu-bar app is running).
///
/// Uses `flock(2)` on a persistent lock file: the kernel releases the lock
/// when the process exits — cleanly or by crash — so a stale lock file can
/// never block a future launch.
enum InstanceLock {
    /// Kept open for the lifetime of the process; the lock dies with us.
    private static var fd: Int32 = -1

    /// Call before any UI or polling starts. If another instance holds the
    /// lock, log it and terminate this process. `--dump` is exempt: it is a
    /// short-lived, read-only diagnostic that exits on its own.
    static func acquireOrExit() {
        let dir = FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/local.containerbar", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else {
            return // Fail open: never block a launch over a filesystem hiccup.
        }
        let path = dir.appendingPathComponent("instance.lock").path
        let opened = open(path, O_RDWR | O_CREAT, 0o644)
        guard opened >= 0 else { return }
        if flock(opened, LOCK_EX | LOCK_NB) != 0 {
            close(opened)
            DebugLog.line("second instance launched, exiting (another ContainerBar is running)")
            FileHandle.standardError.write(Data("ContainerBar is already running; exiting.\n".utf8))
            exit(0)
        }
        fd = opened
    }
}
