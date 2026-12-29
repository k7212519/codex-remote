import CryptoKit
import Foundation
import Network
import Security

struct PairCode: Sendable, Decodable {
    let address, fingerprint, code: String
    let expiresAt: String?
    static func validAddress(_ address: String) -> Bool {
        guard let c = URLComponents(string: address), let host = c.host, IPv4Address(host) != nil,
            let port = c.port, (1...65535).contains(port)
        else { return false }
        return address == "https://\(host):\(port)"
    }
    var needsPIN: Bool { code.isEmpty }

    func entering(_ pin: String) throws -> Self {
        guard needsPIN else { return self }
        guard pin.wholeMatch(of: /[0-9]{8}/) != nil else { throw Failure("请输入 Mac 上的八位配对码。") }
        return Self(address: address, fingerprint: fingerprint, code: pin, expiresAt: nil)
    }

    static func parse(_ text: String) throws -> Self {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.utf8.count < 8192, let url = URLComponents(string: raw),
            ["http", "https"].contains(url.scheme), url.host?.isEmpty == false,
            url.user == nil, url.password == nil, url.query == nil, url.path == "/",
            let match = url.percentEncodedFragment?.wholeMatch(of: /remote=([0-9.]+:[0-9]+)&sha256=([0-9a-f]{64})/),
            validAddress("https://\(match.1)")
        {
            return Self(address: "https://\(match.1)", fingerprint: String(match.2), code: "", expiresAt: nil)
        }
        // Older Mac releases used a JSON QR containing the one-time credential.
        guard raw.utf8.count < 8192, let item = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
            validAddress(item.address), item.fingerprint.wholeMatch(of: /[0-9a-f]{64}/) != nil,
            item.code.wholeMatch(of: /[0-9a-f]{32}/) != nil
        else {
            throw Failure("请扫描 Mac「远程连接」中的二维码，或粘贴完整配对链接，再输入八位配对码。")
        }
        if let expires = item.expiresAt {
            guard let date = try? Date(expires, strategy: .iso8601), date > Date() else {
                throw Failure("配对码无效或已过期，请在 Mac 上重新生成。")
            }
        }
        return item
    }
}

struct Computer: Sendable, Codable, Identifiable, Equatable {
    var id = UUID()
    var name, deviceId, address, fingerprint, token: String
    var addresses: [String] = []
    var temporary: Bool?
    var cache = false
    var passwordRequired = false
}

enum Keychain {
    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Bundle.main.bundleIdentifier ?? "Remote",
            kSecAttrAccount as String: "computers.v1",
        ]
    }
    static func load() throws -> [Computer] {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let result = SecItemCopyMatching(q as CFDictionary, &item)
        if result == errSecItemNotFound { return [] }
        guard result == errSecSuccess, let data = item as? Data else { throw Failure("无法读取钥匙串，请解锁设备后重试。") }
        return try JSONDecoder().decode([Computer].self, from: data)
    }
    static func save(_ list: [Computer]) throws {
        let q = query
        let values = [
            kSecValueData as String: try JSONEncoder().encode(list) as Any,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        var result = SecItemUpdate(q as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound { result = SecItemAdd(q.merging(values) { $1 } as CFDictionary, nil) }
        guard result == errSecSuccess else { throw Failure("无法写入钥匙串，请解锁设备后重试。") }
    }
}

private final class Trust: NSObject, URLSessionTaskDelegate {
    let pin: String
    init(_ pin: String) { self.pin = pin }
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (
        URLSession.AuthChallengeDisposition, URLCredential?
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
            let trust = challenge.protectionSpace.serverTrust,
            let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
            (SecCertificateCopyData(leaf) as Data).sha256 == pin
        else { return (.cancelAuthenticationChallenge, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

extension Data {
    var sha256: String { SHA256.hash(data: self).map { String(format: "%02x", $0) }.joined() }
}

actor Gateway {
    private let session: URLSession
    private let address, token: String
    private var grant: String?

    init(address: String, fingerprint: String, token: String = "") {
        self.address = address
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 40
        config.timeoutIntervalForResource = 125
        session = URLSession(configuration: config, delegate: Trust(fingerprint), delegateQueue: nil)
    }
    deinit { session.invalidateAndCancel() }

    static func pair(_ code: PairCode, name: String, remember: Bool = true) async throws -> Computer {
        struct Pair: Sendable, Encodable {
            let name, code: String
            var remember = true
        }
        struct Paired: Sendable, Decodable {
            let token, deviceId: String
            var deviceName: String?
            let version: Int
            enum CodingKeys: String, CodingKey {
                case token, deviceId, deviceName
                case version = "protocol"
            }
        }
        let api = Gateway(address: code.address, fingerprint: code.fingerprint)
        let p: Paired = try await api.post("pair", Pair(name: name, code: code.code, remember: remember))
        guard p.version == 1, p.token.wholeMatch(of: /[a-f0-9]{64}/) != nil, !p.deviceId.isEmpty else {
            throw Failure("此版本不支持该 Mac 网关。")
        }
        return Computer(
            name: p.deviceName ?? "Mac", deviceId: p.deviceId, address: code.address,
            fingerprint: code.fingerprint,
            token: p.token, addresses: [code.address], temporary: !remember)
    }

    private func request(
        _ path: String, query: [String: String] = [:], method: String = "GET", body: Data? = nil,
        mime: String = "application/json", upload: URL? = nil
    ) async throws -> Data {
        guard PairCode.validAddress(address), var components = URLComponents(string: address) else {
            throw Failure("网关地址无效")
        }
        components.path = "/v1/" + path
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(
                of: "+", with: "%2B")
        }
        guard let url = components.url else { throw Failure("请求地址无效") }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        req.setValue(grant, forHTTPHeaderField: "X-Codex-Unlock")
        if method == "POST" {
            req.setValue(mime, forHTTPHeaderField: "Content-Type")
            req.httpBody = body
            if path == "command" || path == "threads/new" {
                req.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
            }
        }
        if path == "dictation" { req.timeoutInterval = 120 }
        let data: Data
        let response: URLResponse
        do {
            if let upload {
                (data, response) = try await session.upload(for: req, fromFile: upload)
            } else {
                (data, response) = try await session.data(for: req)
            }
        } catch {
            try Task.checkCancellation()
            if let e = error as? URLError,
                [.cancelled, .secureConnectionFailed, .serverCertificateUntrusted, .userCancelledAuthentication]
                    .contains(e.code)
            {
                throw Failure("无法验证 Mac 证书，请核对网关地址和配对码。")
            }
            throw Failure(method == "GET" ? "无法连接 Mac，请检查本地网络权限、地址和服务状态。" : "未收到回执，请先在 Mac 上核对结果，避免重复操作。")
        }
        guard let http = response as? HTTPURLResponse else { throw Failure("网关响应无效") }
        guard (200..<300).contains(http.statusCode) else {
            let message = try? JSONDecoder().decode([String: String].self, from: data)
            throw Failure(message?["error"] ?? "网关错误 \(http.statusCode)", http.statusCode)
        }
        return data
    }
    func get<T: Decodable & Sendable>(_ path: String, _ query: [String: String] = [:]) async throws -> T {
        try JSONDecoder().decode(T.self, from: await request(path, query: query))
    }
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, _ value: B) async throws -> T {
        let data = try JSONEncoder().encode(value)
        guard data.count <= 65536 else { throw Failure("请求过长，请缩短内容。") }
        return try JSONDecoder().decode(T.self, from: await request(path, method: "POST", body: data))
    }
    func unlock(_ password: String) async throws {
        let result: Receipt = try await post("unlock", ["password": password])
        guard let key = result.grant else { throw Failure("未获得解锁凭据") }
        grant = key
    }
    func lock() async throws {
        defer { grant = nil }
        let _: Receipt = try await post("lock", [String: String]())
    }
    func delete(_ path: String, _ query: [String: String] = [:]) async throws {
        _ = try await request(path, query: query, method: "DELETE")
    }
    func upload(_ file: Attachment, to id: String) async throws -> String {
        let data = try await request(
            "attachments", query: ["threadId": id, "name": file.name], method: "POST",
            mime: "application/octet-stream", upload: file.url)
        guard let key = try JSONDecoder().decode(Receipt.self, from: data).id else { throw Failure("上传未返回文件编号") }
        return key
    }
    func download(_ file: RemoteFile, from id: String) async throws -> Data {
        try await request("file", query: ["threadId": id, "id": file.id])
    }
    func dictate(_ data: Data, engine: String) async throws -> String {
        let reply = try await request(
            "dictation", query: ["engine": engine], method: "POST", body: data, mime: "audio/pcm;rate=24000")
        return try JSONDecoder().decode(Receipt.self, from: reply).text ?? ""
    }
    func poll(after prior: Snapshot?, listOnly: Bool = false) async throws -> Snapshot? {
        var query = listOnly ? ["list": "1"] : ["delta": "1", "window": "1", "stream": "1", "idle": "1"]
        if let prior { query["after"] = String(prior.version) }
        let response: Snapshot = try await get("state", query)
        return response.merged(with: prior)
    }
}
