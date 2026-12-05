import Foundation
import CxxHash

/// A 16-byte content fingerprint (XXH3-128) of a file, computed by streaming so a large file's bytes never all sit in
/// memory at once. The same content always yields the same fingerprint — the whole point of global de-duplication —
/// regardless of the path, name, or metadata it lives under.
///
/// `files` rows each carry one `content_id` (see `IndexStore`), so two paths whose bytes match share one content entry
/// and one set of `segments`; embedding happens once, ever, per content.
public struct ContentHash: Hashable, Sendable {
    /// The 16 bytes of the XXH3-128 digest, in the header's canonical order (low64 then high64, each little-endian).
    public let bytes: [UInt8]

    /// The first 8 bytes, hexadecimal, for logs and the "saved" statistic; enough to tell fingerprints apart by eye
    /// without spraying a full 128 bits into every line.
    public var short: String {
        bytes.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The full 16 bytes, hexadecimal (32 characters).
    public var hex: String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// Streaming XXH3-128 over a file, read a fixed block at a time. The C side keeps the state, so the block size only
/// bounds how much Foundation hands it at once — the hash itself is identical whatever `blockBytes` is.
public enum ContentHasher {
    /// Bytes read per update; 4 MB by default (`IndexOptions`'s hashing block), small enough to smooth out memory while
    /// staying far larger than the per-update overhead.
    public static let defaultBlockBytes = 4 << 20

    /// The XXH3-128 fingerprint of `url`'s contents, read a `blockBytes` chunk at a time. `shouldStop` is polled between
    /// blocks so a long hash (a >1 GB file) can be abandoned the moment the caller no longer needs the answer. Throws
    /// on an unreadable file, a mid-read failure, or `shouldStop` becoming true.
    public static func of(_ url: URL, blockBytes: Int = ContentHasher.defaultBlockBytes,
                          shouldStop: () -> Bool = { false }) throws -> ContentHash {
        let reader: FileHandle
        do {
            reader = try FileHandle(forReadingFrom: url)
        } catch {
            throw error
        }

        guard let state = XXH3_createState() else {
            try? reader.close()
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
        }

        do {
            defer {
                XXH3_freeState(state)
                try? reader.close()
            }

            // XXH_OK == 0; anything else is an error code reported by the streaming API. `XXH_errorcode` is imported
            // from C as an enum, so compare its raw value rather than the C literal 0.
            guard XXH3_128bits_reset(state).rawValue == 0 else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
            }

            let blockCount = max(blockBytes, 1)
            while !shouldStop() {
                let data: Data
                do {
                    data = try reader.read(upToCount: blockCount) ?? Data()
                } catch {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path,
                                                                      NSUnderlyingErrorKey: error])
                }
                if data.isEmpty { break }
                let status = data.withUnsafeBytes { raw -> XXH_errorcode in
                    XXH3_128bits_update(state, raw.baseAddress, raw.count)
                }
                guard status.rawValue == 0 else {
                    throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path])
                }
            }
            if shouldStop() { throw CancellationError() }

            // XXH128_hash_t is returned by value; its layout (low64, high64) is part of the stable C API.
            let digest = XXH3_128bits_digest(state)
            var bytes = [UInt8](repeating: 0, count: 16)
            for index in 0..<8 {
                bytes[index] = UInt8(truncatingIfNeeded: digest.low64 >> UInt64(8 * index))
                bytes[index + 8] = UInt8(truncatingIfNeeded: digest.high64 >> UInt64(8 * index))
            }
            return ContentHash(bytes: bytes)
        } catch {
            throw error
        }
    }
}
