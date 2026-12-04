import CryptoKit
import Foundation
import Network

enum ChatGPTAuth {
    static let authorizeURL = "https://auth.openai.com/api/accounts/authorize"
    static let tokenURL = "https://auth.openai.com/api/accounts/oauth/token"
    static let apiBase = "https://api.openai.com/v1"
    static let legacyCodexBase = "https://chatgpt.com/backend-api/codex"
    static let resource = "https://api.openai.com/v1"
    static let dynamicClientID = "dynamic_agent_client"
    static let agentNameHint = "Axiom"
    static let callbackPath = "/auth/callback"
    static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"
    static let hostIDKey = "chatgpt.extAgentHostID"
    private static let refreshSkew: TimeInterval = 2 * 60

    struct Credential: Equatable, Sendable {
        var refresh: String
        var access: String
        var expires: Double
        var accountId: String? = nil
        var clientId: String
        var idToken: String? = nil

        var expiresDate: Date {
            Date(timeIntervalSince1970: expires > 1_000_000_000_000 ? expires / 1000 : expires)
        }
    }

    struct ConnectSession: Equatable, Sendable {
        var url: URL
        var verifier: String
        var state: String
        var redirectURI: String = ""
        var clientId: String = ChatGPTAuth.dynamicClientID
    }

    static func hostID(defaults: UserDefaults = .standard) -> String {
        if let existing = defaults.string(forKey: hostIDKey)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existing.isEmpty
        {
            if existing.contains(":") {
                return existing
            }
            let upgraded = "urn:uuid:\(existing.lowercased())"
            defaults.set(upgraded, forKey: hostIDKey)
            return upgraded
        }
        let created = "urn:uuid:\(UUID().uuidString.lowercased())"
        defaults.set(created, forKey: hostIDKey)
        return created
    }

    static func serialize(_ credential: Credential) -> String {
        var object: [String: Any] = [
            "type": "oauth",
            "refresh": credential.refresh,
            "access": credential.access,
            "expires": credential.expires,
            "clientId": credential.clientId
        ]
        if let accountId = credential.accountId {
            object["accountId"] = accountId
        }
        if let idToken = credential.idToken {
            object["idToken"] = idToken
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return text
    }

    static func parse(_ value: String) -> Credential? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{"),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["type"] as? String == "oauth",
              let refresh = object["refresh"] as? String, !refresh.isEmpty,
              let access = object["access"] as? String,
              let clientId = object["clientId"] as? String,
              !clientId.isEmpty,
              clientId != dynamicClientID,
              let expiresValue = object["expires"]
        else {
            return nil
        }
        let expires: Double
        if let value = expiresValue as? Double {
            expires = value
        } else if let value = expiresValue as? Int {
            expires = Double(value)
        } else if let value = expiresValue as? NSNumber {
            expires = value.doubleValue
        } else {
            return nil
        }
        let accountId = object["accountId"] as? String
        let idToken = object["idToken"] as? String
        return Credential(
            refresh: refresh,
            access: access,
            expires: expires,
            accountId: accountId,
            clientId: clientId,
            idToken: idToken
        )
    }

    static func isFresh(_ credential: Credential, now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard !credential.access.isEmpty else { return false }
        let expires = credential.expires > 1_000_000_000_000 ? credential.expires / 1000 : credential.expires
        return expires - refreshSkew > now
    }

    static func startConnect(
        redirectURI: String = "http://127.0.0.1/auth/callback",
        clientID: String? = nil,
        hostID: String? = nil,
        idTokenHint: String? = nil
    ) -> ConnectSession {
        let verifier = randomToken(32)
        let state = randomToken(16)
        let nonce = randomToken(16)
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let trimmedClientID = clientID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedClientID = trimmedClientID.isEmpty ? dynamicClientID : trimmedClientID
        let isDynamic = resolvedClientID == dynamicClientID
        let resolvedHostID = hostID ?? Self.hostID()
        var components = URLComponents(string: authorizeURL)!
        var items = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: resolvedClientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "resource", value: resource),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "ext_agent_host_id", value: resolvedHostID)
        ]
        if isDynamic {
            items.append(URLQueryItem(name: "agent_name_hint", value: agentNameHint))
        } else if let idTokenHint, !idTokenHint.isEmpty {
            items.append(URLQueryItem(name: "id_token_hint", value: idTokenHint))
        }
        components.queryItems = items
        return ConnectSession(
            url: components.url!,
            verifier: verifier,
            state: state,
            redirectURI: redirectURI,
            clientId: resolvedClientID
        )
    }

    static func parseAuthorizationInput(_ input: String) throws -> (code: String, state: String?, clientId: String?) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ChatGPTAuthError.message(String(localized: "Paste the authorization code to continue."))
        }
        if let url = URL(string: trimmed), let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if let code = components.queryItems?.first(where: { $0.name == "code" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines),
               !code.isEmpty
            {
                let state = components.queryItems?.first(where: { $0.name == "state" })?.value
                let clientId = components.queryItems?.first(where: { $0.name == "client_id" })?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
                return (code, state, (clientId?.isEmpty == false) ? clientId : nil)
            }
        }
        if let hash = trimmed.firstIndex(of: "#") {
            let code = trimmed[..<hash].trimmingCharacters(in: .whitespacesAndNewlines)
            let state = trimmed[trimmed.index(after: hash)...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !code.isEmpty else {
                throw ChatGPTAuthError.message(String(localized: "Paste the authorization code to continue."))
            }
            return (code, state.isEmpty ? nil : state, nil)
        }
        return (trimmed, nil, nil)
    }

    static func assertState(session: ConnectSession, parsedState: String?) throws {
        if let parsedState, parsedState != session.state {
            throw ChatGPTAuthError.message(String(localized: "This sign-in expired. Try connecting again."))
        }
    }

    static func exchangeCode(
        code: String,
        verifier: String,
        clientId: String,
        redirectURI: String
    ) async throws -> Credential {
        let resolvedClientID = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedClientID.isEmpty, resolvedClientID != dynamicClientID else {
            throw ChatGPTAuthError.message(String(localized: "Paste the full redirect URL from the browser to connect ChatGPT."))
        }
        return try await tokenRequest([
            "grant_type": "authorization_code",
            "client_id": resolvedClientID,
            "code": code,
            "redirect_uri": redirectURI,
            "code_verifier": verifier,
            "resource": resource
        ], clientId: resolvedClientID, fallback: String(localized: "Could not connect ChatGPT subscription."))
    }

    static func refresh(_ credential: Credential) async throws -> Credential {
        guard !credential.clientId.isEmpty, credential.clientId != dynamicClientID else {
            throw ChatGPTAuthError.message(String(localized: "Sign in to ChatGPT in Settings"))
        }
        var next = try await tokenRequest([
            "grant_type": "refresh_token",
            "client_id": credential.clientId,
            "refresh_token": credential.refresh
        ], clientId: credential.clientId, fallback: String(localized: "Could not refresh ChatGPT subscription."), previous: credential)
        if next.accountId == nil {
            next.accountId = credential.accountId
        }
        if next.idToken == nil {
            next.idToken = credential.idToken
        }
        return next
    }

    static func freshCredential(_ secret: String) async throws -> Credential {
        guard let credential = parse(secret) else {
            throw ChatGPTAuthError.message(String(localized: "Sign in to ChatGPT in Settings"))
        }
        if isFresh(credential) {
            return credential
        }
        return try await refresh(credential)
    }

    static func applyHeaders(_ request: inout URLRequest, accessToken: String) {
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
    }

    static func accountID(from jwt: String) -> String? {
        guard let payload = decodeJWT(jwt) else { return nil }
        if let auth = payload["https://api.openai.com/auth"] as? [String: Any],
           let nested = auth["chatgpt_account_id"] as? String, !nested.isEmpty
        {
            return nested
        }
        if let direct = payload["chatgpt_account_id"] as? String, !direct.isEmpty {
            return direct
        }
        if let organizations = payload["organizations"] as? [[String: Any]],
           let id = organizations.first?["id"] as? String, !id.isEmpty
        {
            return id
        }
        return nil
    }

    static func residency(from jwt: String) -> String? {
        guard let payload = decodeJWT(jwt) else { return nil }
        let nested = (payload["https://api.openai.com/auth"] as? [String: Any])?["chatgpt_compute_residency"] as? String
        let residency = nested ?? (payload["chatgpt_compute_residency"] as? String)
        guard let residency, !residency.isEmpty, residency != "no_constraint" else {
            return nil
        }
        return residency
    }

    private static func tokenRequest(
        _ fields: [String: String],
        clientId: String,
        fallback: String,
        previous: Credential? = nil
    ) async throws -> Credential {
        guard let url = URL(string: tokenURL) else {
            throw ChatGPTAuthError.message(fallback)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = fields
            .map { "\(encode($0.key))=\(encode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status < 400, let access = object["access_token"] as? String, !access.isEmpty else {
            if let description = object["error_description"] as? String, !description.isEmpty {
                throw ChatGPTAuthError.message(description)
            }
            if let errorMessage = SSEParser.errorMessage(in: object), !errorMessage.isEmpty {
                throw ChatGPTAuthError.message(errorMessage)
            }
            throw ChatGPTAuthError.message(fallback)
        }
        let expiresIn = (object["expires_in"] as? Double) ?? (object["expires_in"] as? Int).map(Double.init) ?? 3600
        let refresh = (object["refresh_token"] as? String) ?? previous?.refresh ?? access
        let idToken = (object["id_token"] as? String) ?? previous?.idToken
        let returnedClientID = (object["client_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalClientID = (returnedClientID?.isEmpty == false) ? returnedClientID! : clientId
        let accountId = accountID(from: idToken ?? "")
            ?? accountID(from: access)
            ?? (object["account_id"] as? String)
            ?? previous?.accountId
        return Credential(
            refresh: refresh,
            access: access,
            expires: Date().timeIntervalSince1970 + expiresIn,
            accountId: accountId,
            clientId: finalClientID,
            idToken: idToken
        )
    }

    private static func decodeJWT(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = payload.count % 4
        if remainder > 0 {
            payload.append(String(repeating: "=", count: 4 - remainder))
        }
        guard let data = Data(base64Encoded: payload),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return object
    }

    private static func randomToken(_ bytes: Int) -> String {
        var buffer = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &buffer)
        return base64URL(Data(buffer))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func encode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+:/?&=%")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

enum ChatGPTAuthError: Error, Equatable {
    case message(String)
}

final class OAuthCallbackServer: @unchecked Sendable {
    private enum State {
        case idle
        case starting(NWListener, CheckedContinuation<String, Error>)
        case listening(NWListener, port: UInt16, CheckedContinuation<URL, Error>?)
        case received(URL)
    }

    private var state: State = .idle

    /// Binds an ephemeral local loopback port and returns its `http://127.0.0.1:<port>/auth/callback` URI.
    func start() async throws -> String {
        switch state {
        case .idle, .received:
            break
        case .starting, .listening:
            throw ChatGPTAuthError.message(String(localized: "Sign-in is already waiting."))
        }
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        let listener = try NWListener(using: parameters)
        return try await withCheckedThrowingContinuation { continuation in
            self.state = .starting(listener, continuation)
            listener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection)
            }
            listener.stateUpdateHandler = { [weak self] listenerState in
                self?.handleListenerState(listenerState, listener: listener)
            }
            listener.start(queue: .main)
        }
    }

    func waitForCallback() async throws -> URL {
        switch state {
        case .received(let url):
            state = .idle
            return url
        case .listening(let listener, let port, nil):
            return try await withCheckedThrowingContinuation { continuation in
                self.state = .listening(listener, port: port, continuation)
            }
        case .idle, .starting, .listening:
            throw ChatGPTAuthError.message(String(localized: "Could not listen for ChatGPT sign-in. Paste the redirect URL."))
        }
    }

    func cancel() {
        switch state {
        case .idle, .received:
            state = .idle
        case .starting(let listener, let continuation):
            state = .idle
            listener.cancel()
            continuation.resume(throwing: CancellationError())
        case .listening(let listener, _, let continuation):
            state = .idle
            listener.cancel()
            continuation?.resume(throwing: CancellationError())
        }
    }

    private func handleListenerState(_ listenerState: NWListener.State, listener: NWListener) {
        switch listenerState {
        case .ready:
            guard case .starting(let active, let continuation) = state, active === listener else { return }
            guard let port = listener.port?.rawValue, port > 0 else {
                state = .idle
                listener.cancel()
                continuation.resume(throwing: ChatGPTAuthError.message(String(localized: "Could not listen for ChatGPT sign-in. Paste the redirect URL.")))
                return
            }
            state = .listening(listener, port: port, nil)
            continuation.resume(returning: "http://127.0.0.1:\(port)\(ChatGPTAuth.callbackPath)")
        case .failed:
            let error = ChatGPTAuthError.message(String(localized: "Could not listen for ChatGPT sign-in. Paste the redirect URL."))
            switch state {
            case .starting(let active, let continuation) where active === listener:
                state = .idle
                listener.cancel()
                continuation.resume(throwing: error)
            case .listening(let active, _, let continuation) where active === listener:
                state = .idle
                listener.cancel()
                continuation?.resume(throwing: error)
            default:
                break
            }
        default:
            break
        }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return }
            let port: UInt16
            if case .listening(_, let activePort, _) = self.state {
                port = activePort
            } else {
                connection.cancel()
                return
            }
            let text = String(data: data ?? Data(), encoding: .utf8) ?? ""
            let path = text.split(separator: "\r\n").first.map(String.init) ?? ""
            let target = path.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            if let url = URL(string: "http://127.0.0.1:\(port)\(target)"),
               url.path == ChatGPTAuth.callbackPath
            {
                let sentence = String(localized: "You can close this window and return to Axiom.")
                self.reply(connection, status: 200, body: "<html><body>\(sentence)</body></html>")
                self.deliver(url)
            } else {
                self.reply(connection, status: 404, body: String(localized: "Not found"))
            }
        }
    }

    private func reply(_ connection: NWConnection, status: Int, body: String) {
        let payload = Data(body.utf8)
        let reason = status == 200 ? "OK" : "Not Found"
        let header = "HTTP/1.1 \(status) \(reason)\r\n"
            + "Content-Type: text/html; charset=utf-8\r\n"
            + "Content-Length: \(payload.count)\r\n"
            + "Connection: close\r\n\r\n"
        var data = Data(header.utf8)
        data.append(payload)
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func deliver(_ url: URL) {
        guard case .listening(let listener, _, let continuation) = state else { return }
        listener.cancel()
        if let continuation {
            state = .idle
            continuation.resume(returning: url)
        } else {
            state = .received(url)
        }
    }
}
