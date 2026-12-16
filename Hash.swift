import Foundation
import CryptoKit

private func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

func sourceKey(_ identifier: String) -> String {
    hex(SHA256.hash(data: Data(identifier.utf8)))
}

// Stream large videos without materializing the entire original in memory.
func contentHash(_ url: URL) throws -> String {
    let stream = try FileHandle(forReadingFrom: url)
    defer { try? stream.close() }
    var state = SHA256()
    while let bytes = try stream.read(upToCount: 2 * 1024 * 1024), !bytes.isEmpty {
        state.update(data: bytes)
    }
    return hex(state.finalize())
}
