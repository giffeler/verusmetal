import Testing
@testable import VerusMetalCore

@Test func preparedHashMatchesReferenceForCachedAndFullNoncePaths() throws {
    let input = (0..<65).map { UInt8(truncatingIfNeeded: $0 * 7) }

    let cached = try PreparedVerusHash(input: Array(input.prefix(64)),
                                       nonceOffset: 0, nonceBytes: 0)
    #expect(try cached.digest() == VerusHash.digest(Array(input.prefix(64))))

    let full = try PreparedVerusHash(input: input, nonceOffset: 0, nonceBytes: 4)
    for nonce: UInt64 in [0, 1, 17, 255] {
        var reference = input
        for index in 0..<4 {
            reference[index] = UInt8(truncatingIfNeeded: nonce >> (8 * index))
        }
        #expect(try full.digest(nonce: nonce) == VerusHash.digest(reference))
    }

    let overlay = try PreparedVerusHash(input: input, nonceOffset: 64, nonceBytes: 1)
    for nonce: UInt64 in [0, 1, 127, 255] {
        var reference = input
        reference[64] = UInt8(nonce)
        #expect(try overlay.digest(nonce: nonce) == VerusHash.digest(reference))
    }
}

@Test func preparedHashComparesTargetWithoutAllocatingEveryDigest() throws {
    let input = (0..<65).map { UInt8(truncatingIfNeeded: $0) }
    let prepared = try PreparedVerusHash(input: input, nonceOffset: 64, nonceBytes: 1)
    let expected = try prepared.digest(nonce: 9)

    #expect(try prepared.digestIfMeetsTarget(
        nonce: 9, targetBigEndian: UInt256.max.bigEndianBytes
    ) == expected)
    let exactTarget = UInt256(bigEndian: Array(expected.reversed()))
    #expect(try prepared.digestIfMeetsTarget(
        nonce: 9, targetBigEndian: exactTarget.bigEndianBytes
    ) == expected)
    #expect(try prepared.digestIfMeetsTarget(
        nonce: 9, targetBigEndian: UInt256.zero.bigEndianBytes
    ) == nil)
}
