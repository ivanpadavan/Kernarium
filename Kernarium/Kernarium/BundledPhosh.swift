// SPDX-License-Identifier: GPL-2.0-or-later

import Compression
import CryptoKit
import Darwin
import Foundation

/// Installs the delivery image once. The disk in Documents belongs to the user.
nonisolated enum BundledPhosh {
    static let filename = "debian-13-phosh.img"

    struct Manifest: Decodable {
        let format: Int
        let filename: String
        let size: UInt64
        let sha256: String
        let compressedSize: UInt64
        let compressedSha256: String
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static var resource: URL? {
        Bundle.main.url(forResource: "EmbeddedPhosh", withExtension: "bundle")
    }

    /// Returns false if another install or an existing disk owns the destination.
    @discardableResult
    static func install(from bundle: URL, into directory: URL) throws -> Bool {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(filename)
        var information = stat()
        if lstat(destination.path, &information) == 0 { return false }
        guard errno == ENOENT else { throw posixFailure() }

        let manifest = try JSONDecoder().decode(Manifest.self,
            from: Data(contentsOf: bundle.appendingPathComponent("manifest.json")))
        guard manifest.format == 1, manifest.filename == filename,
              manifest.size > 0, manifest.size <= UInt64(Int64.max), manifest.compressedSize > 0,
              validDigest(manifest.sha256), validDigest(manifest.compressedSha256) else {
            throw Failure(message: "The bundled Phosh image manifest is invalid.")
        }
        let payload = bundle.appendingPathComponent("image.lzfse")
        let attributes = try manager.attributesOfItem(atPath: payload.path)
        guard (attributes[.size] as? NSNumber)?.uint64Value == manifest.compressedSize else {
            throw Failure(message: "The bundled Phosh image is incomplete.")
        }
        let volume = try manager.attributesOfFileSystem(forPath: directory.path)
        if let available = volume[.systemFreeSize] as? NSNumber,
           available.uint64Value < manifest.size {
            throw Failure(message: "There is not enough free space to prepare Phosh.")
        }

        let staging = directory.appendingPathComponent(".phosh-install-\(UUID().uuidString)")
        guard manager.createFile(atPath: staging.path, contents: nil,
                                 attributes: [.posixPermissions: 0o600]) else {
            throw Failure(message: "Cannot create the Phosh disk.")
        }
        defer { try? manager.removeItem(at: staging) }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        try decode(payload, into: output, manifest: manifest)
        try output.synchronize()
        try Task.checkCancellation()
        // RENAME_EXCL also protects a disk copied into Documents during decoding.
        guard renameatx_np(AT_FDCWD, staging.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return false }
            throw posixFailure()
        }
        return true
    }

    private static func decode(_ source: URL, into output: FileHandle, manifest: Manifest) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let capacity = 1024 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { buffer.deallocate() }
        var stream = compression_stream(dst_ptr: buffer, dst_size: 0,
                                        src_ptr: UnsafePointer(buffer), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZFSE) != COMPRESSION_STATUS_ERROR else {
            throw Failure(message: "Cannot initialize the Phosh image decoder.")
        }
        defer { compression_stream_destroy(&stream) }
        var rawDigest = SHA256()
        var compressedDigest = SHA256()
        var rawBytes: UInt64 = 0
        var compressedBytes: UInt64 = 0
        var ended = false
        while let chunk = try autoreleasepool(invoking: { try input.read(upToCount: capacity) }), !chunk.isEmpty {
            try Task.checkCancellation()
            guard !ended else { throw Failure(message: "The bundled Phosh image has trailing data.") }
            compressedBytes += UInt64(chunk.count)
            guard compressedBytes <= manifest.compressedSize else {
                throw Failure(message: "The bundled Phosh image changed during installation.")
            }
            compressedDigest.update(data: chunk)
            try chunk.withUnsafeBytes { bytes in
                stream.src_ptr = bytes.bindMemory(to: UInt8.self).baseAddress!
                stream.src_size = bytes.count
                repeat {
                    try Task.checkCancellation()
                    stream.dst_ptr = buffer
                    stream.dst_size = capacity
                    let before = stream.src_size
                    let result = compression_stream_process(&stream, 0)
                    let count = capacity - stream.dst_size
                    guard result != COMPRESSION_STATUS_ERROR,
                          count > 0 || stream.src_size < before || result == COMPRESSION_STATUS_END else {
                        throw Failure(message: "The bundled Phosh image cannot be decoded.")
                    }
                    rawBytes += UInt64(count)
                    guard rawBytes <= manifest.size else {
                        throw Failure(message: "The bundled Phosh image exceeds its declared size.")
                    }
                    if count > 0 {
                        let data = Data(bytes: buffer, count: count)
                        rawDigest.update(data: data)
                        try output.write(contentsOf: data)
                    }
                    if result == COMPRESSION_STATUS_END {
                        guard stream.src_size == 0 else {
                            throw Failure(message: "The bundled Phosh image has trailing data.")
                        }
                        ended = true
                        break
                    }
                } while stream.src_size > 0 || stream.dst_size == 0
            }
        }
        guard ended, rawBytes == manifest.size, compressedBytes == manifest.compressedSize,
              hex(rawDigest.finalize()) == manifest.sha256,
              hex(compressedDigest.finalize()) == manifest.compressedSha256 else {
            throw Failure(message: "The bundled Phosh image failed its integrity check.")
        }
    }

    private static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func posixFailure() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
