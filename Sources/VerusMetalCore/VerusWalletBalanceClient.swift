import Foundation

public struct VerusWalletBalance: Equatable, Sendable {
    public let confirmedBalance: Decimal
    public let totalReceived: Decimal
    public let fetchedAt: Date

    public var formattedConfirmedBalance: String { Self.format(confirmedBalance) }
    public var formattedTotalReceived: String { Self.format(totalReceived) }

    private static func format(_ value: Decimal) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 8
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSDecimalNumber(decimal: value)) ?? NSDecimalNumber(decimal: value).stringValue
    }
}

public enum VerusWalletBalanceError: Error, LocalizedError {
    case invalidAddress
    case invalidResponse
    case httpStatus(Int)
    case rpc(String)

    public var errorDescription: String? {
        switch self {
        case .invalidAddress: "The transparent Verus address is invalid."
        case .invalidResponse: "The Verus RPC returned an invalid balance response."
        case .httpStatus(let status): "The Verus RPC returned HTTP status \(status)."
        case .rpc(let message): "Verus RPC error: \(message)"
        }
    }
}

/// Reads public, transparent-address balances only. No wallet keys or credentials are sent.
public final class VerusWalletBalanceClient: @unchecked Sendable {
    private let session: URLSession
    private let endpoint = URL(string: "https://rpc.verus.cx/")!

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetch(address: String) async throws -> VerusWalletBalance {
        guard VerusAddress.isValid(address) else {
            throw VerusWalletBalanceError.invalidAddress
        }

        var request = URLRequest(url: endpoint, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(
            RPCRequest(params: [RPCParameters(addresses: [address])])
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VerusWalletBalanceError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            throw VerusWalletBalanceError.httpStatus(http.statusCode)
        }
        return try Self.decodeResponse(data, fetchedAt: Date())
    }

    public static func decodeResponse(
        _ data: Data,
        fetchedAt: Date = Date()
    ) throws -> VerusWalletBalance {
        let response = try JSONDecoder().decode(RPCResponse.self, from: data)
        if let error = response.error {
            throw VerusWalletBalanceError.rpc(error.message)
        }
        guard let result = response.result,
              result.balance.value >= 0,
              result.received.value >= 0 else {
            throw VerusWalletBalanceError.invalidResponse
        }
        let divisor = Decimal(100_000_000)
        return VerusWalletBalance(
            confirmedBalance: result.balance.value / divisor,
            totalReceived: result.received.value / divisor,
            fetchedAt: fetchedAt
        )
    }
}

private struct RPCRequest: Encodable {
    let jsonrpc = "1.0"
    let id = "verusmetal-wallet-balance"
    let method = "getaddressbalance"
    let params: [RPCParameters]
}

private struct RPCParameters: Encodable {
    let addresses: [String]
}

private struct RPCResponse: Decodable {
    let result: RPCBalanceResult?
    let error: RPCError?
}

private struct RPCBalanceResult: Decodable {
    let balance: FlexibleAmount
    let received: FlexibleAmount
}

private struct RPCError: Decodable {
    let message: String
}

private struct FlexibleAmount: Decodable {
    let value: Decimal

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let string = try? container.decode(String.self),
           let amount = Decimal(string: string, locale: Locale(identifier: "en_US_POSIX")) {
            value = amount
            return
        }
        if let amount = try? container.decode(Decimal.self) {
            value = amount
            return
        }
        throw DecodingError.dataCorruptedError(
            in: container,
            debugDescription: "Expected a numeric amount or a numeric string."
        )
    }
}
