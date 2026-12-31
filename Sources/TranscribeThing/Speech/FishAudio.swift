import Foundation
import Observation

/// Read Aloud's two voices, from Fish Audio's library: the user picked them by ear (Алёна and Егор).
enum ReadAloudVoice: String, CaseIterable, Codable, Sendable {
    case female, male

    var title: String {
        switch self {
        case .female: "Female"
        case .male: "Male"
        }
    }

    /// The voice's model on Fish Audio (`reference_id`).
    var referenceID: String {
        switch self {
        case .female: "34d923cdf67f41b1b53b52c0d12a8786"
        case .male: "de9a2c99fcee4dfbbaec90327eab36d8"
        }
    }

    var other: ReadAloudVoice { self == .female ? .male : .female }
}

/// What Fish Audio said about a key (`GET /apikey/self`).
struct FishKeyInfo: Equatable, Sendable {
    /// What the key may do: "tts:write" is what Read Aloud needs.
    var scopes: [String]
    /// USD the key may still spend this period, when it has a limit.
    var spendRemaining: Double?

    var canSpeak: Bool { scopes.isEmpty || scopes.contains("tts:write") }
}

enum FishKeyStatus: Equatable, Sendable {
    case missing, checking
    case works(FishKeyInfo)
    /// Fish Audio didn't accept the key.
    case invalid
    /// The key works, but may not make speech (a scoped key without "tts:write").
    case cantSpeak
    case offline
    case failed(String)

    var isUsable: Bool {
        switch self {
        case .works, .checking, .offline, .failed: true
        case .missing, .invalid, .cantSpeak: false
        }
    }
}

enum FishAudioError: Error, Equatable, Sendable {
    case missingKey
    case invalidKey
    /// 402: nothing left to pay with (the free model's fair use, or the account's credit).
    case noCredit
    case rateLimited
    case offline
    case timeout
    case server(status: Int, message: String)

    /// One line for the pill's message or the page's status.
    var message: String {
        switch self {
        case .missingKey: "Add a Fish Audio key in API Keys."
        case .invalidKey: "Fish Audio didn’t accept the key."
        case .noCredit: "Fish Audio has no credit left for this key."
        case .rateLimited: "Fish Audio is busy. Try again in a minute."
        case .offline: "No connection."
        case .timeout: "Fish Audio didn’t answer in time."
        case .server(let status, let message):
            message.isEmpty ? "Fish Audio failed (\(status))." : "Fish Audio failed: \(message)"
        }
    }
}

/// Fish Audio's REST API: the key's check and speech, streamed as 16-bit mono PCM.
struct FishAudioClient: Sendable {
    static let baseURL = URL(string: "https://api.fish.audio")!
    /// S3 Pro, free under fair use. Without this header a request goes to the paid `s3-pro`.
    static let model = "s3-pro-free"
    static let sampleRate: Double = 24_000

    private let session: URLSession

    init(session: URLSession = .fishAudio) {
        self.session = session
    }

    func keyInfo(apiKey: String) async throws -> FishKeyInfo {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("apikey/self"))
        request.httpMethod = "GET"
        request.timeoutInterval = 20
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await transport { try await session.data(for: request) }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Self.error(status: status, data: data) }
        return Self.keyInfo(from: data)
    }

    /// The JSON body of a speech request.
    static func speechBody(text: String, voice: ReadAloudVoice) -> Data {
        let body: [String: Any] = [
            "text": text,
            "reference_id": voice.referenceID,
            "format": "pcm",
            "sample_rate": Int(sampleRate),
            "latency": "balanced",
            "normalize": true,
        ]
        return (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
    }

    /// `text` spoken by `voice`: 16-bit little-endian mono PCM at `sampleRate`, in pieces as Fish Audio streams them.
    func speech(text: String, voice: ReadAloudVoice, apiKey: String) -> AsyncThrowingStream<Data, Error> {
        var request = URLRequest(url: Self.baseURL.appendingPathComponent("v1/tts"))
        request.httpMethod = "POST"
        // Idle time: the first bytes take a few seconds, then they keep coming.
        request.timeoutInterval = 45
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.model, forHTTPHeaderField: "model")
        request.httpBody = Self.speechBody(text: text, voice: voice)
        let session = session
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let (bytes, response) = try await transport { try await session.bytes(for: request) }
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    guard status == 200 else {
                        var body = Data()
                        for try await byte in bytes where body.count < 4096 { body.append(byte) }
                        throw Self.error(status: status, data: body)
                    }
                    // 0.1 s of audio a piece: small enough to start playing early, big enough to be cheap.
                    let piece = Int(Self.sampleRate / 10) * 2
                    var buffer = Data()
                    buffer.reserveCapacity(piece)
                    for try await byte in bytes {
                        buffer.append(byte)
                        if buffer.count >= piece {
                            continuation.yield(buffer)
                            buffer = Data()
                            buffer.reserveCapacity(piece)
                        }
                    }
                    if !buffer.isEmpty { continuation.yield(buffer) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: Self.mapped(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Helpers

    private func transport<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            throw Self.mapped(error)
        }
    }

    static func mapped(_ error: Error) -> Error {
        if error is FishAudioError || error is CancellationError { return error }
        if let error = error as? URLError {
            switch error.code {
            case .cancelled: return CancellationError()
            case .timedOut: return FishAudioError.timeout
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                 .dnsLookupFailed, .internationalRoamingOff, .dataNotAllowed:
                return FishAudioError.offline
            default: return FishAudioError.server(status: 0, message: error.localizedDescription)
            }
        }
        return error
    }

    static func error(status: Int, data: Data) -> FishAudioError {
        switch status {
        case 401, 403: return .invalidKey
        case 402: return .noCredit
        case 429: return .rateLimited
        default:
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            let message = (json?["message"] as? String) ?? ""
            return .server(status: status, message: message)
        }
    }

    static func keyInfo(from data: Data) -> FishKeyInfo {
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let scopes = (json["effective_scopes"] as? [String]) ?? (json["scopes"] as? [String]) ?? []
        let remaining = (json["spend_remaining_usd"] as? String).flatMap(Double.init)
            ?? (json["spend_remaining_usd"] as? Double)
        return FishKeyInfo(scopes: scopes, spendRemaining: remaining)
    }
}

extension URLSession {
    /// Fish Audio's requests: no cookies or cache, fail fast when offline.
    static let fishAudio: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 3600
        config.urlCache = nil
        return URLSession(configuration: config)
    }()
}

/// The user's Fish Audio key: stored in its key file (`KeyFileStore`), checked against `GET /apikey/self`. Read Aloud
/// is locked until there is one.
@MainActor @Observable
final class FishAudioAccount {
    @ObservationIgnored private let keyStore: KeyFileStore
    @ObservationIgnored private let client: FishAudioClient
    @ObservationIgnored private var cachedKey: String?
    @ObservationIgnored private var hasReadKey = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isPreview = false
    @ObservationIgnored private(set) var lastCheckedAt: Date?

    private(set) var status: FishKeyStatus = .missing
    /// "sk-fish-••••3f9a"
    private(set) var maskedKey: String?

    init(keyStore: KeyFileStore, client: FishAudioClient = FishAudioClient()) {
        self.keyStore = keyStore
        self.client = client
        // A small file: read at once, so Read Aloud isn't shown locked while a key is saved.
        readKey()
    }

    static func preview(status: FishKeyStatus) -> FishAudioAccount {
        let account = FishAudioAccount(keyStore: .inMemory(status == .missing ? nil : "sk-fish-preview3f9a"))
        account.isPreview = true
        account.status = status
        if status != .missing { account.maskedKey = "sk-fish-••••3f9a" }
        return account
    }

    /// A key is saved: Read Aloud is open.
    var hasKey: Bool {
        if !hasReadKey { readKey() }
        return cachedKey != nil
    }

    func apiKey() -> String? {
        if !hasReadKey { readKey() }
        return cachedKey
    }

    private func readKey() {
        cachedKey = try? keyStore.lookup()
        hasReadKey = true
        maskedKey = cachedKey.map(Self.mask)
    }

    func setKey(_ raw: String) async {
        let key = OpenRouterAccount.sanitize(raw)
        guard !key.isEmpty else {
            removeKey()
            return
        }
        do {
            try keyStore.write(key)
        } catch {
            Log.app.error("Couldn't save the Fish Audio key: \(String(describing: error), privacy: .public)")
            status = .failed("Couldn’t save the key on this Mac.")
            return
        }
        hasReadKey = true
        cachedKey = key
        maskedKey = Self.mask(key)
        await validate()
    }

    func removeKey() {
        generation += 1
        keyStore.delete()
        hasReadKey = true
        cachedKey = nil
        maskedKey = nil
        status = .missing
    }

    func validate(quietly: Bool = false) async {
        guard !isPreview else { return }
        generation += 1
        let current = generation
        if !hasReadKey { readKey() }
        guard let key = cachedKey else {
            status = .missing
            return
        }
        if !quietly { status = .checking }
        let outcome: Result<FishKeyInfo, Error>
        do {
            outcome = .success(try await client.keyInfo(apiKey: key))
        } catch {
            outcome = .failure(error)
        }
        guard current == generation else { return }
        lastCheckedAt = Date()
        switch outcome {
        case .success(let info): status = info.canSpeak ? .works(info) : .cantSpeak
        case .failure(let error): status = Self.status(for: error)
        }
    }

    /// A request Read Aloud made found the key rejected: the page says so without another check.
    func noteFailure(_ error: FishAudioError) {
        guard error == .invalidKey else { return }
        generation += 1
        status = .invalid
    }

    func refreshIfStale(maxAge: TimeInterval, now: Date = Date()) {
        guard !isPreview, hasKey else { return }
        if case .checking = status { return }
        if let last = lastCheckedAt, now.timeIntervalSince(last) < maxAge { return }
        Task { await self.validate(quietly: lastCheckedAt != nil) }
    }

    nonisolated static func status(for error: Error) -> FishKeyStatus {
        switch error as? FishAudioError {
        case .invalidKey?: .invalid
        case .offline?: .offline
        case let error?: .failed(error.message)
        case nil: .failed(error.localizedDescription)
        }
    }

    /// "sk-fish-••••3f9a"
    nonisolated static func mask(_ key: String) -> String {
        let prefix = key.hasPrefix("sk-fish-") ? "sk-fish-" : ""
        let tail = key.count > prefix.count + 4 ? String(key.suffix(4)) : ""
        return "\(prefix)••••\(tail)"
    }
}
