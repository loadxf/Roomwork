import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

enum Failure: Error, Equatable {
    case origin, input, unauthorized, denied, stale, expired, policy, runner, offline, insecure
    case incompatible, unsafePreview, proof, storage, unknown, admin

    var message: String {
        switch self {
        case .origin: return "Enter only the trusted HTTPS host and port 8766. Remove any path, query or sign-in details."
        case .input: return "Check the required text and length, then try again."
        case .unauthorized: return "Access ended. Request a new one-time code from your desktop."
        case .denied: return "This record is unavailable. Refresh access or check the project on desktop."
        case .stale: return "This changed on another device. Refresh and review the current version."
        case .expired: return "Review expired. Request a fresh preview."
        case .policy: return "The service declined this request. Check the fields and include all constraints in your excerpt."
        case .runner: return "Runner unavailable. Check its status on desktop and refresh before trying again."
        case .offline: return "Host unreachable. Check power, network and the trusted address."
        case .insecure: return "Secure connection failed. Verify the host and certificate on desktop. Redirects are blocked."
        case .incompatible: return "Unexpected service data. Check that both devices use Roomwork local/1."
        case .unsafePreview: return "These details don’t match your selection or local setup. Nothing was approved. Review again."
        case .proof: return "Proof is incomplete or belongs to another attempt. Refresh before relying on this result."
        case .storage: return "Couldn’t secure local data. Unlock the phone and check available space. Check activity on desktop."
        case .unknown: return "No reliable response. Check the current state before trying again."
        case .admin: return "This code belongs to the desktop. Revoke that device there and create a phone invitation."
        }
    }
}

struct Device: Codable {
    let token, deviceId, expiresAt: String
    let admin: Bool
}

struct Connection: Codable {
    let origin: String
    let device: Device
}

struct Mutation: Codable, Identifiable {
    let id: String
    let path: String
    let body: Data
    let draft: String?

    init<T: Encodable>(_ path: String, _ payload: T, draft: String? = nil) throws {
        self.id = UUID().uuidString
        self.path = path
        self.draft = draft
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        self.body = try encoder.encode(payload)
    }
}

struct NewRoom: Encodable {
    let name: String
    let coderName, checkerName: String?
}

struct NoteInput: Encodable { let text: String; let audienceEpoch: Int }
struct ItemUpdate: Encodable { let done: Bool; let expectedRevision: Int }
struct PrivateInput: Encodable {
    let text, intent: String
    let files: [String] = []
}
struct ReleaseInput: Encodable {
    let intakeRevision: Int
    let roomId: String
    let spans: [Span]
    let files: [String] = []
}
struct Decision: Encodable { let verdict, manifestDigest, nonce: String }
struct DecisionResult: Decodable { let objective: Objective? }
struct Revocation: Decodable { let revoked: Bool }

struct Endpoint {
    let origin: String

    init(_ text: String) throws {
        guard text.utf8.count <= 280, text.hasPrefix("https://"), text.hasSuffix(":8766"),
              let parts = URLComponents(string: text), parts.scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == 8766,
              parts.path.isEmpty, parts.query == nil, parts.fragment == nil,
              text == "https://\(host):8766", parts.url?.absoluteString == text,
              host.range(of: #"^([A-Za-z0-9-]+\.)*[A-Za-z0-9-]+$|^\[[a-fA-F0-9:]+\]$"#,
                         options: .regularExpression) != nil
        else { throw Failure.origin }
        origin = text
    }

    func request(_ path: String, token: String?, mutation: Mutation?) throws -> URLRequest {
        let prefix = path.hasPrefix("/proposal/v1/") ? "" : "/local/v1"
        guard path.first == "/", path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            .allSatisfy({ $0.range(of: #"^[a-zA-Z0-9_-]{1,96}$"#, options: .regularExpression) != nil }),
              let url = URL(string: origin + prefix + path),
              (path == "/pair") == (token == nil), mutation == nil || mutation?.path == path
        else { throw Failure.incompatible }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        request.setValue(path.hasSuffix("/patch") ? "text/plain" : "application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let token {
            guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.unauthorized }
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }
        if let mutation {
            request.httpMethod = "POST"
            request.httpBody = mutation.body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(mutation.id, forHTTPHeaderField: "Idempotency-Key")
        }
        return request
    }
}

protocol Transport {
    func send(_ request: URLRequest) async throws -> Data
}

final class HTTPS: NSObject, Transport, URLSessionTaskDelegate {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.urlCredentialStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForResource = 24
        return URLSession(configuration: c, delegate: HTTPS(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func send(_ request: URLRequest) async throws -> Data {
        do {
            let (data, response) = try await Self.session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Failure.insecure }
            switch http.statusCode {
            case 200:
                if request.value(forHTTPHeaderField: "Accept") == "text/plain" {
                    guard http.mimeType == "text/plain", http.value(forHTTPHeaderField: "Content-Disposition")
                        == "attachment; filename=\"proposal.patch\"" else { throw Failure.proof }
                } else if http.mimeType != "application/json" { throw Failure.incompatible }
                return data
            case 300..<400: throw Failure.insecure
            case 401: throw Failure.unauthorized
            case 403, 404: throw Failure.denied
            case 409, 410: throw Failure.stale
            case 422: throw Failure.policy
            case 503: throw Failure.runner
            default: throw Failure.unknown
            }
        } catch let error as URLError {
            switch error.code {
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection:
                throw Failure.insecure
            default: throw Failure.offline
            }
        }
    }
}

struct Service {
    let transport: Transport
    let connection: Connection

    static func decode<T: Decodable>(_ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(T.self, from: data) }
        catch { throw Failure.incompatible }
    }

    static func pair(origin: String, code: String, transport: Transport) async throws -> Connection {
        let endpoint = try Endpoint(origin)
        guard code.hasText, code.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
        else { throw Failure.input }
        let command = try Mutation("/pair", ["code": code, "name": "Roomwork iPhone"])
        let request = try endpoint.request(command.path, token: nil, mutation: command)
        let device: Device = try decode(await transport.send(request))
        guard !device.admin else { throw Failure.admin }
        guard !device.token.isEmpty, !device.deviceId.isEmpty, let expiry = device.expiresAt.instant, expiry > Date()
        else { throw Failure.unauthorized }
        return Connection(origin: origin, device: device)
    }

    func get<T: Decodable>(_ path: String) async throws -> T {
        try await exchange(path: path, mutation: nil)
    }

    func post<T: Decodable>(_ mutation: Mutation) async throws -> T {
        try await exchange(path: mutation.path, mutation: mutation)
    }

    private func exchange<T: Decodable>(path: String, mutation: Mutation?) async throws -> T {
        let request = try Endpoint(connection.origin).request(path, token: connection.device.token, mutation: mutation)
        return try Self.decode(await transport.send(request))
    }
}
