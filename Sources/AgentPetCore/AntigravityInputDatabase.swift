import CSQLite
import Darwin
import Foundation

/// Snapshot the exact database and WAL without opening a live SQLite connection.
/// SQLite may use writable shared memory even with a read-only connection.
enum AntigravityInputDatabase {
    struct Revision: Equatable {
        fileprivate let main: FileRevision
        fileprivate let wal: FileRevision?
    }

    fileprivate struct FileRevision: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let mode: mode_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            mode = info.st_mode
            modifiedSeconds = info.st_mtimespec.tv_sec
            modifiedNanoseconds = info.st_mtimespec.tv_nsec
            changedSeconds = info.st_ctimespec.tv_sec
            changedNanoseconds = info.st_ctimespec.tv_nsec
        }

        var isRegular: Bool { (mode & S_IFMT) == S_IFREG }

        static func read(_ path: String) -> FileRevision? {
            var info = stat()
            guard lstat(path, &info) == 0 else { return nil }
            return FileRevision(info)
        }
    }

    static func revision(_ path: String) -> Revision? {
        guard let main = FileRevision.read(path), main.isRegular else { return nil }
        return Revision(main: main, wal: FileRevision.read(path + "-wal"))
    }

    static func read<T>(_ path: String, decode: (OpaquePointer?) -> T?) -> T? {
        let maximumFileSize: off_t = 64 * 1_024 * 1_024
        let journal = path + "-journal"
        guard let before = revision(path), before.main.size <= maximumFileSize,
              FileRevision.read(journal) == nil else { return nil }

        let result: T?
        if let wal = before.wal {
            guard wal.isRegular, wal.size <= maximumFileSize else { return nil }
            result = readWAL(path, revision: before, wal: wal, decode: decode)
        } else {
            result = readSQLite(path, immutable: true, decode: decode)
        }
        guard before == revision(path), FileRevision.read(journal) == nil else { return nil }
        return result
    }

    private static func readWAL<T>(_ path: String, revision before: Revision, wal: FileRevision,
                                   decode: (OpaquePointer?) -> T?) -> T? {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent("ap-agy-input-" + UUID().uuidString)
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? fm.removeItem(at: directory) }
            let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard directoryFD >= 0 else { return nil }
            defer { close(directoryFD) }
            guard try copy(path, expected: before.main, into: directoryFD, named: "snapshot.db"),
                  try copy(path + "-wal", expected: wal, into: directoryFD, named: "snapshot.db-wal"),
                  before == revision(path) else { return nil }
            let snapshot = directory.appendingPathComponent("snapshot.db").path
            guard try hasWALFormat(database: snapshot, walSize: wal.size) else { return nil }
            // Let SQLite replay committed frames on the private copy. Immutable
            // mode on the system SQLite may read only the main file, ignoring WAL.
            return readSQLite(snapshot, immutable: false, decode: decode)
        } catch { return nil }
    }

    private static func copy(_ path: String, expected: FileRevision, into directory: Int32, named name: String) throws -> Bool {
        let source = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard source >= 0 else { return false }
        let input = FileHandle(fileDescriptor: source, closeOnDealloc: true)
        defer { try? input.close() }
        var info = stat()
        guard fstat(source, &info) == 0, FileRevision(info) == expected else { return false }
        // APFS clones avoid repeatedly copying conversation contents. Limit
        // the fallback to the bytes in the already validated source revision.
        if fclonefileat(source, directory, name, 0) == 0 { return true }
        let target = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard target >= 0 else { return false }
        let output = FileHandle(fileDescriptor: target, closeOnDealloc: true)
        defer { try? output.close() }
        var remaining = Int(expected.size)
        while remaining > 0 {
            guard let bytes = try input.read(upToCount: min(remaining, 65_536)), !bytes.isEmpty else { return false }
            try output.write(contentsOf: bytes)
            remaining -= bytes.count
        }
        return true
    }

    private static func hasWALFormat(database: String, walSize: off_t) throws -> Bool {
        let main = try FileHandle(forReadingFrom: URL(fileURLWithPath: database))
        defer { try? main.close() }
        guard let header = try main.read(upToCount: 20), header.count == 20,
              header.prefix(16) == Data("SQLite format 3\0".utf8), header[18] == 2, header[19] == 2 else { return false }
        // A completed truncate checkpoint can legitimately leave an empty WAL.
        if walSize == 0 { return true }
        let wal = try FileHandle(forReadingFrom: URL(fileURLWithPath: database + "-wal"))
        defer { try? wal.close() }
        guard let bytes = try wal.read(upToCount: 32), bytes.count == 32 else { return false }
        func word(_ range: Range<Int>, littleEndian: Bool = false) -> UInt32 {
            let octets = littleEndian ? Array(bytes[range].reversed()) : Array(bytes[range])
            return octets.reduce(0) { ($0 << 8) | UInt32($1) }
        }
        let magic = word(0..<4)
        let mainPageSize = Int(header[16]) * 256 + Int(header[17])
        guard magic == 0x377f0682 || magic == 0x377f0683, word(4..<8) == 3_007_000,
              word(8..<12) == (mainPageSize == 1 ? 65_536 : mainPageSize) else { return false }

        // A broken header can make SQLite ignore the WAL and silently return
        // older state. Verify its checksum before SQLite checks the frames.
        let littleEndian = magic == 0x377f0682
        var first: UInt32 = 0
        var second: UInt32 = 0
        for offset in stride(from: 0, to: 24, by: 8) {
            first = first &+ word(offset..<(offset + 4), littleEndian: littleEndian) &+ second
            second = second &+ word((offset + 4)..<(offset + 8), littleEndian: littleEndian) &+ first
        }
        return first == word(24..<28) && second == word(28..<32)
    }

    private static func readSQLite<T>(_ path: String, immutable: Bool, decode: (OpaquePointer?) -> T?) -> T? {
        var components = URLComponents(url: URL(fileURLWithPath: path), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "mode", value: "ro")]
        if immutable { components?.queryItems?.append(URLQueryItem(name: "immutable", value: "1")) }
        var database: OpaquePointer?
        guard let uri = components?.string,
              sqlite3_open_v2(uri, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            return nil
        }
        defer { sqlite3_close(database) }
        return decode(database)
    }
}
