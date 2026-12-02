import Testing
import Foundation
import VerusMetalCore

@Test func walletBalanceDecoderConvertsSatoshisExactly() throws {
    let data = Data(#"{"result":{"balance":"123456789","received":200000000},"error":null}"#.utf8)
    let fetchedAt = Date(timeIntervalSince1970: 1_800_000_000)
    let balance = try VerusWalletBalanceClient.decodeResponse(data, fetchedAt: fetchedAt)

    #expect(balance.confirmedBalance == Decimal(string: "1.23456789"))
    #expect(balance.totalReceived == Decimal(string: "2"))
    #expect(balance.fetchedAt == fetchedAt)
}

@Test func walletBalanceDecoderRejectsRPCFailures() {
    let data = Data(#"{"result":null,"error":{"code":-5,"message":"Invalid address"}}"#.utf8)
    do {
        _ = try VerusWalletBalanceClient.decodeResponse(data)
        Issue.record("Expected RPC failure to be rejected.")
    } catch let error as VerusWalletBalanceError {
        if case .rpc(let message) = error {
            #expect(message == "Invalid address")
        } else {
            Issue.record("Unexpected wallet balance error: \(error)")
        }
    } catch {
        Issue.record("Unexpected decoder error: \(error)")
    }
}

@Test func walletBalanceDecoderRejectsNegativeValues() {
    let data = Data(#"{"result":{"balance":-1,"received":0},"error":null}"#.utf8)
    do {
        _ = try VerusWalletBalanceClient.decodeResponse(data)
        Issue.record("Expected negative balance to be rejected.")
    } catch let error as VerusWalletBalanceError {
        #expect(error.localizedDescription.contains("invalid balance response"))
    } catch {
        Issue.record("Unexpected decoder error: \(error)")
    }
}
