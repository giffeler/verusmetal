import Testing
@testable import VerusMetalCore

@Test func cpuAndMetalNonceResidueClassesDoNotOverlap() throws {
    let workerCount = 2
    let stride = UInt64(workerCount + 1)
    var workers = (0...workerCount).map {
        NonceSequence(start: UInt64($0), maximum: 29, stride: stride)
    }

    var seen = Set<UInt64>()
    for _ in 0..<10 {
        for index in workers.indices {
            let nonce = try workers[index].take(1)
            #expect(seen.insert(nonce).inserted)
        }
    }

    #expect(seen.count == 30)
    #expect(seen == Set((0...29).map(UInt64.init)))
}

@Test func nonceSequenceStopsAtInclusiveMaximumWithoutOverflow() throws {
    var sequence = NonceSequence(start: UInt64.max - 1, maximum: UInt64.max, stride: 2)
    #expect(try sequence.take(1) == UInt64.max - 1)
    #expect(throws: VerusError.self) {
        try sequence.take(1)
    }
}

@Test func partialBatchUsesAllRemainingNonces() throws {
    var sequence = NonceSequence(start: 1, maximum: 7, stride: 2)
    let batch = try sequence.takeUpTo(10)
    #expect(batch.first == 1)
    #expect(batch.count == 4)
    #expect(throws: VerusError.self) {
        try sequence.takeUpTo(1)
    }
}

@Test func fullUInt64NonceRangeCanAllocatePartialBatches() throws {
    var sequence = NonceSequence(start: 0, maximum: UInt64.max, stride: 1)
    let first = try sequence.takeUpTo(3)
    #expect(first.first == 0)
    #expect(first.count == 3)
    let second = try sequence.takeUpTo(3)
    #expect(second.first == 3)
    #expect(second.count == 3)
}

@Test func nonceSequenceStartingBeyondMaximumIsExhausted() throws {
    var sequence = NonceSequence(start: 8, maximum: 7, stride: 1)
    #expect(throws: VerusError.self) {
        try sequence.takeUpTo(1)
    }
}

@Test func metalSearchPreservesStridedNonceMapping() throws {
    let solver = try MetalVerusSolver(batchSize: 4, validation: true)
    let job = try makeJob()
    let first: UInt64 = 2
    let step: UInt64 = 3
    let result = try solver.search(job: job, firstNonce: first,
                                   count: 4, nonceStep: step)
    #expect(result.candidates.count == 4)
    for (index, candidate) in result.candidates.enumerated() {
        let expectedNonce = first + UInt64(index) * step
        #expect(candidate.nonce == expectedNonce)
        #expect(candidate.digest == VerusHash.digest(try job.input(nonce: expectedNonce)))
    }
}
