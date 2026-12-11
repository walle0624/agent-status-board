import Darwin
import Foundation

/// What stat(2) says about a file's current bytes: device + inode (the hooks
/// replace a record by rename, which gives it a new inode), size, and the
/// modification and status-change times to the nanosecond (any write, append
/// or rename moves the status-change time). Equal stamps ⇒ the file wasn't
/// touched.
///
/// When the path is a symlink, the link's own inode and status-change time are
/// part of the stamp too: replacing the link — even pointing it back at the
/// same target, or moving the same link away and back — changes the stamp, so
/// a read that raced a link swap can't be remembered under the target's stamp.
///
/// Assumes writers go through write(2) / rename(2), as every writer here does
/// (record.sh, classify.py, SessionDismiss): a write through a shared memory
/// mapping doesn't move the timestamps until it's synced.
struct StatStamp: Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let size: Int64
    let modifiedSec: Int
    let modifiedNsec: Int
    let changedSec: Int
    let changedNsec: Int
    /// The symlink's own (inode, status-change sec, nsec); nil for a non-link.
    let link: [Int]?

    /// The stamp of the file at `path` (symlinks followed, like reading it
    /// does), or nil when it can't be stat'ed (gone, or no permission to read
    /// its attributes).
    init?(path: String) {
        var st = stat()
        guard lstat(path, &st) == 0 else { return nil }
        if (st.st_mode & S_IFMT) == S_IFLNK {
            link = [Int(truncatingIfNeeded: st.st_ino), st.st_ctimespec.tv_sec, st.st_ctimespec.tv_nsec]
            guard stat(path, &st) == 0 else { return nil }
        } else {
            link = nil
        }
        device = st.st_dev
        inode = st.st_ino
        size = st.st_size
        modifiedSec = st.st_mtimespec.tv_sec
        modifiedNsec = st.st_mtimespec.tv_nsec
        changedSec = st.st_ctimespec.tv_sec
        changedNsec = st.st_ctimespec.tv_nsec
    }
}

/// Remembers a value computed from a file's contents, by path, and hands it
/// back while the file's `StatStamp` is unchanged — so the 3-second refresh
/// doesn't re-read and re-parse files nobody wrote to.
///
/// • A changed stamp (rewrite, rename over, append, touch) runs `load` again.
/// • `load` returning nil means "couldn't read it now": nothing is remembered,
///   so a transient failure is retried on the next pass.
/// • A path that can't be stat'ed isn't cached at all: `load` runs every time,
///   exactly as before caching (a file can be readable while its attributes
///   aren't; a deleted file simply fails to load).
/// • `retain(only:)` forgets paths a pass no longer saw (deleted files).
/// The stamp is taken BEFORE `load` reads the file, so a write racing the
/// read can only cost one extra reload next pass — never keep a stale value.
final class FileStampCache<Value: Sendable>: @unchecked Sendable {
    private struct Entry {
        let stamp: StatStamp
        let variant: Int
        let value: Value
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var loads = 0

    /// The value for the file at `path`. `variant` distinguishes different
    /// computations over the same file (e.g. a different tail length); a
    /// different variant is a miss.
    func value(at path: String, variant: Int = 0, load: () -> Value?) -> Value? {
        guard let stamp = StatStamp(path: path) else {
            lock.withLock {
                loads += 1
                _ = entries.removeValue(forKey: path)
            }
            return load()
        }
        if let hit = lock.withLock({ entries[path] }), hit.stamp == stamp, hit.variant == variant {
            return hit.value
        }
        let value = load()
        lock.withLock {
            loads += 1
            if let value {
                entries[path] = Entry(stamp: stamp, variant: variant, value: value)
            } else {
                entries.removeValue(forKey: path)
            }
        }
        return value
    }

    /// Forget every path not in `paths`.
    func retain(only paths: Set<String>) {
        lock.withLock { entries = entries.filter { paths.contains($0.key) } }
    }

    /// Paths currently remembered.
    var count: Int { lock.withLock { entries.count } }

    /// How many times `load` has run — lets tests prove an unchanged file is
    /// not read again.
    var loadCount: Int { lock.withLock { loads } }
}
