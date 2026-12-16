import Foundation

public enum DNSPingFailure: Error, Equatable {
    case timeout
    case network
    case http(Int)
    case invalidResponse

    public var label: String {
        switch self {
        case .timeout: return "таймаут"
        case .network: return "TLS/сеть"
        case .http(let code): return "HTTP \(code)"
        case .invalidResponse: return "неверный ответ DoH"
        }
    }
}

public struct DNSPingAddressResult: Equatable {
    public let address: String
    public let latencyMs: Int?
    public let failure: DNSPingFailure?

    public init(address: String, latencyMs: Int?, failure: DNSPingFailure?) {
        self.address = address
        self.latencyMs = latencyMs
        self.failure = failure
    }

    public static func success(address: String, latencyMs: Int) -> DNSPingAddressResult {
        DNSPingAddressResult(address: address, latencyMs: max(0, latencyMs), failure: nil)
    }

    public static func failure(address: String, _ failure: DNSPingFailure) -> DNSPingAddressResult {
        DNSPingAddressResult(address: address, latencyMs: nil, failure: failure)
    }

    public var isSuccess: Bool { latencyMs != nil }

    public var detail: String {
        if let latencyMs = latencyMs { return "\(address): \(latencyMs) мс" }
        return "\(address): \(failure?.label ?? "нет ответа")"
    }
}

public struct DNSPingProfileResult: Equatable {
    public let profile: Profile
    public let addresses: [DNSPingAddressResult]

    public init(profile: Profile, addresses: [DNSPingAddressResult]) {
        self.profile = profile
        self.addresses = addresses
    }

    public var latencyMs: Int? {
        addresses.compactMap { $0.latencyMs }.min()
    }

    public var isAvailable: Bool { latencyMs != nil }

    public var suffix: String {
        if let latencyMs = latencyMs { return " · \(latencyMs) мс" }
        return " · нет ответа"
    }

    public var detail: String {
        addresses.map { $0.detail }.joined(separator: "\n")
    }
}

public struct DNSPingHTTPResponse: Equatable {
    public let latencyMs: Int
    public let status: Int
    public let contentType: String
    public let body: Data

    public init(latencyMs: Int, status: Int, contentType: String, body: Data) {
        self.latencyMs = latencyMs
        self.status = status
        self.contentType = contentType
        self.body = body
    }
}

public struct DNSPingSnapshot: Equatable {
    public let name: String
    public let ipv4: [String]
    public let ipv6: [String]
    public let endpoint: String

    public init(_ profile: Profile) {
        name = profile.name
        ipv4 = profile.ipv4
        ipv6 = profile.ipv6
        endpoint = profile.endpoint
    }
}

public struct DNSPingResults: Equatable {
    public let snapshot: [DNSPingSnapshot]
    public let profileResults: [DNSPingProfileResult]

    public init(profiles: [Profile], results: [DNSPingProfileResult]) {
        snapshot = profiles.map(DNSPingSnapshot.init)
        profileResults = results
    }

    public func matches(_ profiles: [Profile]) -> Bool {
        snapshot == profiles.map(DNSPingSnapshot.init)
    }

    public func result(for profile: Profile) -> DNSPingProfileResult? {
        profileResults.first { $0.profile.name == profile.name && $0.profile.endpoint == profile.endpoint }
    }
}

public struct DNSPingStore: Equatable {
    public private(set) var results: DNSPingResults?

    public init() {}

    @discardableResult
    public mutating func reconcile(with profiles: [Profile]) -> Bool {
        guard let results = results, !results.matches(profiles) else { return false }
        self.results = nil
        return true
    }

    public mutating func store(_ profileResults: [DNSPingProfileResult], for profiles: [Profile]) {
        results = DNSPingResults(profiles: profiles, results: profileResults)
    }

    public mutating func clear() { results = nil }

    public func result(for profile: Profile) -> DNSPingProfileResult? {
        results?.result(for: profile)
    }
}

public enum DNSPing {
    public static let defaultConcurrency = 6

    public typealias Transport = (Profile, String) -> Result<DNSPingHTTPResponse, DNSPingFailure>

    public static func evaluate(_ response: Result<DNSPingHTTPResponse, DNSPingFailure>, address: String) -> DNSPingAddressResult {
        switch response {
        case .failure(let failure):
            return .failure(address: address, failure)
        case .success(let response):
            guard response.status == 200 else { return .failure(address: address, .http(response.status)) }
            let mime = response.contentType.split(separator: ";", maxSplits: 1).first?
                .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
            guard mime == "application/dns-message",
                  DNSMessage.validate(response.body, for: DNSMessage.probe, requireAnswer: true) else {
                return .failure(address: address, .invalidResponse)
            }
            return .success(address: address, latencyMs: response.latencyMs)
        }
    }

    public static func parseCurlResponse(_ output: Data, status: Int32) -> Result<DNSPingHTTPResponse, DNSPingFailure> {
        guard status == 0 else {
            return .failure(status == 28 ? .timeout : .network)
        }
        guard let split = output.lastIndex(of: 10) else {
            return .failure(.network)
        }
        let metadata = String(decoding: output[(split + 1)...], as: UTF8.self)
        let parts = metadata.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, let httpCode = Int(parts[0]),
              let seconds = Double(parts[2].trimmingCharacters(in: .whitespaces)) else {
            return .failure(.network)
        }
        guard httpCode != 0 else { return .failure(.network) }
        let latency = max(0, Int((seconds * 1000).rounded()))
        let body = Data(output[..<split])
        return .success(DNSPingHTTPResponse(latencyMs: latency, status: httpCode,
                                            contentType: String(parts[1]), body: body))
    }

    public static func check(profiles: [Profile],
                             concurrency: Int = defaultConcurrency,
                             transport: @escaping (Profile, String) -> Result<DNSPingHTTPResponse, DNSPingFailure>) throws -> [DNSPingProfileResult] {
        guard concurrency > 0 else { throw SwitcherError("Некорректное число параллельных проверок.") }
        return check(profiles: profiles, concurrency: concurrency) { profile, address in
            evaluate(transport(profile, address), address: address)
        }
    }

    public static func check(profiles: [Profile],
                             concurrency: Int = defaultConcurrency,
                             probe: @escaping (Profile, String) -> DNSPingAddressResult) -> [DNSPingProfileResult] {
        let lock = NSLock()
        var addressResults: [Int: [DNSPingAddressResult]] = [:]
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = max(1, concurrency)
        for (profileIndex, profile) in profiles.enumerated() {
            addressResults[profileIndex] = []
            for address in profile.ipv4 {
                queue.addOperation {
                    let result = probe(profile, address)
                    lock.lock()
                    addressResults[profileIndex, default: []].append(result)
                    lock.unlock()
                }
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        return profiles.enumerated().map { index, profile in
            let ordered = (addressResults[index] ?? []).sorted {
                (profile.ipv4.firstIndex(of: $0.address) ?? 0) < (profile.ipv4.firstIndex(of: $1.address) ?? 0)
            }
            return DNSPingProfileResult(profile: profile, addresses: ordered)
        }
    }
}
