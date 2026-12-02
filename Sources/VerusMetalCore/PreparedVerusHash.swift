import Foundation

/// Reusable CPU hash state for one serial worker. Each worker owns its own buffers.
public final class PreparedVerusHash {
    public let usesCachedHash: Bool
    private let input: [UInt8]
    private let nonceOffset: Int
    private let nonceBytes: Int
    private let prepared: UnsafeMutableRawPointer
    private let scratch: UnsafeMutableRawPointer
    private let output: UnsafeMutableRawPointer
    private let size: Int

    public init(input: [UInt8], nonceOffset: Int, nonceBytes: Int) throws {
        guard input.count <= 4096, (0...8).contains(nonceBytes), nonceOffset >= 0,
              nonceOffset <= input.count, nonceBytes <= input.count-nonceOffset
        else { throw VerusError.invalid("Invalid prepared hash layout") }
        prepared = .allocate(byteCount: 8896, alignment: 16)
        scratch = .allocate(byteCount: 8896, alignment: 16)
        output = .allocate(byteCount: 32, alignment: 16)
        self.input = input.isEmpty ? [0] : input
        self.size = input.count
        self.nonceOffset = nonceOffset
        self.nonceBytes = nonceBytes
        usesCachedHash = nonceBytes == 0 || nonceOffset >= (input.count/32)*32
        self.input.withUnsafeBufferPointer {
            vm_cpu_prepare($0.baseAddress!, UInt32(input.count), prepared)
        }
    }

    deinit {
        prepared.deallocate()
        scratch.deallocate()
        output.deallocate()
    }

    @inline(__always)
    private func finish(nonce: UInt64) throws {
        if nonceBytes > 0 && nonceBytes < 8 && nonce >= (UInt64(1) << (8 * nonceBytes)) {
            throw VerusError.invalid("Nonce exceeds solution space")
        }
        let mode = input.withUnsafeBufferPointer {
            vm_cpu_finish_nonce($0.baseAddress!, UInt32(size), UInt32(nonceOffset),
                                UInt32(nonceBytes), nonce, prepared, scratch,
                                output.assumingMemoryBound(to: UInt8.self))
        }
        guard mode >= 0 else {
            throw VerusError.invalid("Invalid prepared hash layout")
        }
    }

    public func digest(nonce: UInt64 = 0) throws -> [UInt8] {
        try finish(nonce: nonce)
        return Array(UnsafeBufferPointer(
            start: output.assumingMemoryBound(to: UInt8.self), count: 32
        ))
    }

    /// Hashes and compares in-place. A Swift array is allocated only for a real
    /// target match, avoiding one heap allocation for every ordinary CPU nonce.
    public func digestIfMeetsTarget(nonce: UInt64,
                                    targetBigEndian: [UInt8]) throws -> [UInt8]? {
        guard targetBigEndian.count == 32 else {
            throw VerusError.invalid("Target must contain exactly 32 bytes")
        }
        try finish(nonce: nonce)
        let bytes = output.assumingMemoryBound(to: UInt8.self)
        for index in 0..<32 {
            let digestByte = bytes[31 - index]
            let targetByte = targetBigEndian[index]
            if digestByte != targetByte {
                return digestByte < targetByte
                    ? Array(UnsafeBufferPointer(start: bytes, count: 32))
                    : nil
            }
        }
        return Array(UnsafeBufferPointer(start: bytes, count: 32))
    }
}
