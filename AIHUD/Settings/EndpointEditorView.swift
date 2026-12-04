import AppKit
import SwiftUI

struct EndpointEditorView: View {
    @Bindable var store: EndpointStore
    let endpoint: ChatEndpoint
    @Environment(\.dismiss) private var dismiss
    private enum ModelListState {
        case idle
        case listing
        case failed(String)

        var isListing: Bool {
            if case .listing = self { return true }
            return false
        }

        var errorMessage: String? {
            if case .failed(let message) = self { return message }
            return nil
        }
    }

    private enum ConnectState {
        case idle
        case starting(server: OAuthCallbackServer)
        case connecting(session: ChatGPTAuth.ConnectSession, server: OAuthCallbackServer)
        case awaitingPaste(session: ChatGPTAuth.ConnectSession)
        case exchanging(session: ChatGPTAuth.ConnectSession)

        var isConnecting: Bool {
            switch self {
            case .starting, .connecting, .exchanging: true
            case .idle, .awaitingPaste: false
            }
        }

        var session: ChatGPTAuth.ConnectSession? {
            switch self {
            case .idle, .starting: nil
            case .connecting(let session, _), .awaitingPaste(let session), .exchanging(let session): session
            }
        }
    }

    @State private var name: String
    @State private var completionsURL: String
    @State private var apiKey: String
    @State private var systemPrompt: String
    @State private var saveError: String?
    @State private var listState: ModelListState
    @State private var connectState: ConnectState = .idle
    @State private var pasteURL = ""

    init(store: EndpointStore, endpoint: ChatEndpoint) {
        self.store = store
        self.endpoint = endpoint
        _name = State(initialValue: endpoint.name)
        _completionsURL = State(initialValue: endpoint.completionsURL)
        _apiKey = State(initialValue: endpoint.usesChatGPTAuth ? "" : store.apiKey(for: endpoint.id))
        _systemPrompt = State(initialValue: endpoint.systemPrompt)
        if let error = store.modelListErrors[endpoint.id], !error.isEmpty {
            _listState = State(initialValue: .failed(error))
        } else {
            _listState = State(initialValue: .idle)
        }
    }

    private var isOnDevice: Bool {
        ChatEndpointCatalog.isOnDevice(endpoint)
    }

    private var isChatGPT: Bool {
        endpoint.kind == .chatgptSubscription
    }

    private var isNew: Bool {
        !store.endpoints.contains(where: { $0.id == endpoint.id })
    }

    private var chatgptConnected: Bool {
        ChatGPTAuth.parse(store.apiKey(for: endpoint.id)) != nil
    }

    private var availableModels: [String] {
        store.endpoints.first(where: { $0.id == endpoint.id })?.availableModels ?? endpoint.availableModels
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField("Name", text: $name)
                    if !isOnDevice && !endpoint.urlIsFixed {
                        TextField("Base URL", text: $completionsURL, prompt: Text("https://host/v1"))
                    }
                } header: {
                    Text(isNew ? String(localized: "Add \(endpoint.name)") : endpoint.name)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                } footer: {
                    if !isOnDevice && !endpoint.urlIsFixed {
                        VStack(alignment: .leading, spacing: 4) {
                            if let hint = EndpointURLWarning.hint(for: endpoint.kind, presetID: endpoint.presetID) {
                                note(hint)
                            }
                            if let warning = EndpointURLWarning.message(for: completionsURL) {
                                Text(warning)
                                    .font(.callout)
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                }
                if isOnDevice {
                    Section {
                        note(String(localized: "Apple Intelligence on this Mac."))
                    }
                } else {
                    Section {
                        if isChatGPT {
                            chatgptAuth
                        } else {
                            SecureField("API key", text: $apiKey)
                        }
                        LabeledContent {
                            Button(listState.isListing ? String(localized: "Refreshing…") : String(localized: "Refresh")) {
                                Task { await refreshModels() }
                            }
                            .disabled(listState.isListing || isNew)
                        } label: {
                            Text("Models")
                            if isNew {
                                Text("Save first, then refresh the list.")
                            } else if availableModels.isEmpty {
                                Text("No models listed yet.")
                            } else {
                                Text("\(availableModels.count) available")
                            }
                        }
                    } header: {
                        Text(isChatGPT ? String(localized: "ChatGPT account") : String(localized: "Authentication"))
                    } footer: {
                        VStack(alignment: .leading, spacing: 4) {
                            if isChatGPT {
                                note(String(localized: "Sign in with a ChatGPT subscription. The token stays in the Keychain."))
                            } else {
                                note(endpoint.kind == .anthropic
                                     ? String(localized: "Sent with the Anthropic Messages API. Stored in the Keychain.")
                                     : String(localized: "Sent with the OpenAI Chat Completions API. Stored in the Keychain."))
                            }
                            if let listError = listState.errorMessage, !listError.isEmpty {
                                Text(listError)
                                    .font(.callout)
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    Section {
                        TextEditor(text: $systemPrompt)
                            .font(.body)
                            .scrollContentBackground(.hidden)
                            .frame(minHeight: 90)
                        DisclosureGroup("Default prompt") {
                            Text(store.defaultSystemPrompt)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } header: {
                        Text("System prompt")
                    } footer: {
                        note(String(localized: "Leave blank to use the default prompt. %datetime% becomes the local date and time when you send."))
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if !isOnDevice && !isNew {
                    Button("Delete", role: .destructive) {
                        store.deleteEndpoint(endpoint.id)
                        dismiss()
                    }
                }
                if let saveError, !saveError.isEmpty {
                    Text(saveError)
                        .font(.callout)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                if !isOnDevice {
                    Button(isNew ? String(localized: "Add") : String(localized: "Save")) {
                        save()
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large)
            .padding(.horizontal, HUDMetrics.inset)
            .padding(.vertical, 14)
        }
        .frame(width: 500, height: 470)
        .onDisappear {
            cancelConnect()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var chatgptAuth: some View {
        LabeledContent {
            if chatgptConnected {
                Button("Disconnect") {
                    store.clearChatSecret(id: endpoint.id)
                }
            } else {
                Button(connectState.isConnecting
                       ? String(localized: "Connecting…")
                       : String(localized: "Connect")) {
                    startChatGPTConnect()
                }
                .disabled(connectState.isConnecting)
            }
        } label: {
            Label(
                chatgptConnected ? String(localized: "Connected") : String(localized: "Not connected"),
                systemImage: chatgptConnected ? "checkmark.circle.fill" : "circle.dashed"
            )
        }
        if !chatgptConnected {
            LabeledContent {
                Button("Finish") {
                    Task { await finishPastedURL() }
                }
                .disabled(pasteURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } label: {
                TextField("Redirect URL", text: $pasteURL, prompt: Text("Or paste the redirect URL"))
                    .labelsHidden()
            }
        }
    }

    private func drafted() -> ChatEndpoint {
        let current = store.endpoints.first(where: { $0.id == endpoint.id }) ?? endpoint
        return ChatEndpoint(
            id: endpoint.id,
            name: name,
            completionsURL: endpoint.urlIsFixed ? endpoint.completionsURL : completionsURL,
            model: current.model,
            systemPrompt: systemPrompt,
            kind: endpoint.kind,
            presetID: endpoint.presetID,
            availableModels: availableModels,
            enablesTools: current.enablesTools,
            prefersAgent: current.prefersAgent
        )
    }

    private func save(listing: Bool = true) {
        let secret = isChatGPT ? store.apiKey(for: endpoint.id) : apiKey
        if let rejection = store.saveEndpoint(drafted(), apiKey: secret) {
            saveError = rejection
            return
        }
        saveError = nil
        if listing {
            Task { await refreshModels() }
        }
        dismiss()
    }

    private func refreshModels() async {
        guard !isNew else { return }
        listState = .listing
        await store.refreshModels(for: endpoint.id)
        if let error = store.modelListErrors[endpoint.id], !error.isEmpty {
            listState = .failed(error)
        } else {
            listState = .idle
        }
    }

    private func cancelConnect() {
        switch connectState {
        case .starting(let server), .connecting(_, let server):
            server.cancel()
        case .idle, .awaitingPaste, .exchanging:
            break
        }
        connectState = .idle
    }

    private func startChatGPTConnect() {
        cancelConnect()
        let existing = ChatGPTAuth.parse(store.apiKey(for: endpoint.id))
        let server = OAuthCallbackServer()
        connectState = .starting(server: server)
        Task {
            var activeSession: ChatGPTAuth.ConnectSession?
            do {
                let redirectURI = try await server.start()
                guard case .starting(let currentServer) = connectState, currentServer === server else {
                    server.cancel()
                    return
                }
                let session = ChatGPTAuth.startConnect(
                    redirectURI: redirectURI,
                    clientID: existing?.clientId,
                    idTokenHint: existing?.idToken
                )
                activeSession = session
                connectState = .connecting(session: session, server: server)
                NSWorkspace.shared.open(session.url)
                let url = try await server.waitForCallback()
                guard case .connecting(let current, let currentServer) = connectState,
                      current == session,
                      currentServer === server
                else {
                    return
                }
                connectState = .exchanging(session: session)
                try await finish(url: url, session: session)
                connectState = .idle
            } catch is CancellationError {
                if let session = activeSession,
                   case .connecting(let current, let currentServer) = connectState,
                   current == session,
                   currentServer === server
                {
                    connectState = .awaitingPaste(session: session)
                    saveError = String(localized: "Could not listen for ChatGPT sign-in. Paste the redirect URL.")
                }
            } catch let error as ChatGPTAuthError {
                connectState = activeSession.map { .awaitingPaste(session: $0) } ?? .idle
                if case .message(let message) = error {
                    saveError = message
                }
            } catch {
                connectState = activeSession.map { .awaitingPaste(session: $0) } ?? .idle
                saveError = String(localized: "Could not connect ChatGPT subscription.")
            }
        }
    }

    private func finishPastedURL() async {
        guard let session = connectState.session else {
            saveError = String(localized: "Press Connect first, then paste the redirect URL.")
            return
        }
        if case .connecting(_, let server) = connectState {
            connectState = .exchanging(session: session)
            server.cancel()
        } else {
            connectState = .exchanging(session: session)
        }
        do {
            let parsed = try ChatGPTAuth.parseAuthorizationInput(pasteURL)
            try ChatGPTAuth.assertState(session: session, parsedState: parsed.state)
            let credential = try await ChatGPTAuth.exchangeCode(
                code: parsed.code,
                verifier: session.verifier,
                clientId: parsed.clientId ?? session.clientId,
                redirectURI: session.redirectURI
            )
            try await storeConnected(credential)
            connectState = .idle
        } catch let error as ChatGPTAuthError {
            connectState = .awaitingPaste(session: session)
            if case .message(let message) = error {
                saveError = message
            }
        } catch {
            connectState = .awaitingPaste(session: session)
            saveError = String(localized: "Could not connect ChatGPT subscription.")
        }
    }

    private func finish(url: URL, session: ChatGPTAuth.ConnectSession) async throws {
        let parsed = try ChatGPTAuth.parseAuthorizationInput(url.absoluteString)
        try ChatGPTAuth.assertState(session: session, parsedState: parsed.state)
        let credential = try await ChatGPTAuth.exchangeCode(
            code: parsed.code,
            verifier: session.verifier,
            clientId: parsed.clientId ?? session.clientId,
            redirectURI: session.redirectURI
        )
        try await storeConnected(credential)
    }

    private func storeConnected(_ credential: ChatGPTAuth.Credential) async throws {
        let secret = ChatGPTAuth.serialize(credential)
        if let rejection = store.saveEndpoint(drafted(), apiKey: secret) {
            saveError = rejection
            return
        }
        saveError = nil
        await refreshModels()
    }
}
