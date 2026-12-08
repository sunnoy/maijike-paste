import CryptoKit
import Foundation

final class CASBlobStore: Sendable {
    let rootDirectory: URL

    init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory
        try? FileManager.default.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    func put(_ data: Data) throws -> String {
        let digest = SHA256.hash(data: data)
        let hash = digest.map { String(format: "%02x", $0) }.joined()
        let target = url(for: hash)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            return hash
        }

        let shardDir = target.deletingLastPathComponent()
        try fm.createDirectory(at: shardDir, withIntermediateDirectories: true)

        let tempURL = shardDir.appendingPathComponent(".\(hash).tmp-\(UUID().uuidString)")
        do {
            try data.write(to: tempURL, options: [])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            if fm.fileExists(atPath: target.path) {
                try? fm.removeItem(at: tempURL)
                return hash
            }
            let result = Darwin.rename(tempURL.path, target.path)
            if result != 0 {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                try? fm.removeItem(at: tempURL)
                throw err
            }
            return hash
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    func get(_ hash: String) -> Data? {
        guard !hash.isEmpty else { return nil }
        let fileURL = url(for: hash)
        return try? Data(contentsOf: fileURL, options: .mappedIfSafe)
    }

    func url(for hash: String) -> URL {
        let prefix = hash.count >= 2 ? String(hash.prefix(2)) : "__"
        return rootDirectory
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(hash, isDirectory: false)
    }

    func contains(_ hash: String) -> Bool {
        guard !hash.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: url(for: hash).path)
    }

    func deleteUnreferenced(keeping activeHashes: Set<String>) throws -> Int {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else { return 0 }

        var deletedCount = 0
        let shardDirs = try fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        )

        for shard in shardDirs {
            let values = try? shard.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                let files = try fm.contentsOfDirectory(at: shard, includingPropertiesForKeys: [.isRegularFileKey], options: [])
                for file in files {
                    let name = file.lastPathComponent
                    if !activeHashes.contains(name) {
                        try fm.removeItem(at: file)
                        if !name.hasPrefix(".") {
                            deletedCount += 1
                        }
                    }
                }
                if (try? fm.contentsOfDirectory(atPath: shard.path))?.isEmpty == true {
                    try? fm.removeItem(at: shard)
                }
            } else {
                let name = shard.lastPathComponent
                if !activeHashes.contains(name) {
                    try fm.removeItem(at: shard)
                    if !name.hasPrefix(".") {
                        deletedCount += 1
                    }
                }
            }
        }
        return deletedCount
    }

    func wipeAll() throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: rootDirectory.path) {
            try fm.removeItem(at: rootDirectory)
        }
        try fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }
}
