import SwiftUI

struct SettingsView: View {
    @EnvironmentObject private var scheduler: RefreshScheduler

    @State private var claudeMode: AccountMode = AppSettings.claudeAccountMode
        ?? (CredentialStore.has(.claudeAnalyticsApiKey) ? .enterprise : .personal)
    @State private var chatgptMode: AccountMode = AppSettings.chatgptAccountMode
        ?? (CredentialStore.has(.openaiAdminApiKey) ? .enterprise : .personal)

    @State private var claudeSessionCookie = CredentialStore.get(.claudeSessionCookie) ?? ""
    @State private var claudeOrgId = CredentialStore.get(.claudeOrgId) ?? ""
    @State private var claudeUsageEndpointOverride = CredentialStore.get(.claudeUsageEndpointOverride) ?? ""
    @State private var claudeAnalyticsApiKey = CredentialStore.get(.claudeAnalyticsApiKey) ?? ""

    @State private var chatgptSessionCookie = CredentialStore.get(.chatgptSessionCookie) ?? ""
    @State private var openaiAdminApiKey = CredentialStore.get(.openaiAdminApiKey) ?? ""

    @State private var refreshIntervalMinutes: Double = RefreshScheduler.shared.intervalMinutes
    @State private var launchAtLogin = LoginItemManager.isEnabled
    @State private var launchAtLoginError: String?
    @State private var loginSheet: LoginProduct?
    @State private var sessionDrafts: [LoginProduct: String] = [:]
    @State private var sessionErrors: [LoginProduct: String] = [:]
    @State private var removingSession: LoginProduct?
    @State private var claudePathError: String?

    var body: some View {
        TabView {
            claudeTab.tabItem { Text("Claude") }
            chatgptTab.tabItem { Text("ChatGPT / Codex") }
            generalTab.tabItem { Text("General") }
        }
        .padding()
        .frame(width: 480, height: 440)
        .sheet(item: $loginSheet) { product in
            LoginCaptureSheet(product: product, requestURLs: sessionURLs(for: product)) { credential in
                saveSession(credential, for: product)
            }
        }
    }

    private var claudeTab: some View {
        Form {
            Picker("Plan type", selection: $claudeMode) {
                Text("Personal (Pro/Max)").tag(AccountMode.personal)
                Text("Enterprise").tag(AccountMode.enterprise)
            }
            .pickerStyle(.segmented)
            .onChange(of: claudeMode) { _, _ in applyClaudeMode() }

            if claudeMode == .personal {
                Section("Session") {
                    sessionControls(.claude, stored: claudeSessionCookie)
                    TextField("Organization ID", text: $claudeOrgId, prompt: Text("Optional override"))
                        .onSubmit { CredentialStore.set(claudeOrgId, for: .claudeOrgId) }
                    TextField("Usage endpoint override", text: $claudeUsageEndpointOverride, prompt: Text("/api/…"))
                        .onSubmit(saveClaudePath)
                    if let claudePathError {
                        Text(claudePathError).foregroundStyle(.secondary)
                    }
                }
                if let error = scheduler.snapshot.claude.errorMessage {
                    Section("Last error") {
                        ScrollView {
                            Text(error)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 90)
                    }
                }
            } else {
                Section("Analytics API") {
                    SecureField("Analytics API key", text: $claudeAnalyticsApiKey)
                        .onSubmit { CredentialStore.set(claudeAnalyticsApiKey, for: .claudeAnalyticsApiKey) }
                    Text("Create one in Claude Console → Settings → Analytics API keys (Claude Enterprise only).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear(perform: persistClaude)
    }

    private var chatgptTab: some View {
        Form {
            Picker("Plan type", selection: $chatgptMode) {
                Text("Personal (Plus/Pro)").tag(AccountMode.personal)
                Text("Enterprise").tag(AccountMode.enterprise)
            }
            .pickerStyle(.segmented)
            .onChange(of: chatgptMode) { _, _ in applyChatGPTMode() }

            if chatgptMode == .personal {
                Section("Session") {
                    sessionControls(.chatgpt, stored: chatgptSessionCookie)
                }
                if let error = scheduler.snapshot.chatgpt.errorMessage {
                    Section("Last error") {
                        ScrollView {
                            Text(error)
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(height: 90)
                    }
                }
            } else {
                Section("Usage API") {
                    SecureField("Admin API key", text: $openaiAdminApiKey)
                        .onSubmit { CredentialStore.set(openaiAdminApiKey, for: .openaiAdminApiKey) }
                    Text("Create one at platform.openai.com → Organization → Admin keys.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onDisappear(perform: persistChatGPT)
    }

    private var generalTab: some View {
        Form {
            Toggle("Launch Token Widgets at login", isOn: $launchAtLogin)
                .onChange(of: launchAtLogin) { _, enabled in
                    do {
                        try LoginItemManager.setEnabled(enabled)
                        launchAtLoginError = nil
                    } catch {
                        launchAtLoginError = error.localizedDescription
                        launchAtLogin = LoginItemManager.isEnabled
                    }
                }

            if let launchAtLoginError {
                Text(launchAtLoginError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Slider(value: $refreshIntervalMinutes, in: 5...60, step: 5) {
                Text("Refresh every \(Int(refreshIntervalMinutes)) minutes")
            }
            .onChange(of: refreshIntervalMinutes) { _, newValue in
                scheduler.intervalMinutes = newValue
            }

            Button {
                Task { await scheduler.refresh() }
            } label: {
                Text("Refresh Now")
            }
        }
    }

    private func applyClaudeMode() {
        AppSettings.claudeAccountMode = claudeMode
        Task { await scheduler.refresh() }
    }

    private func applyChatGPTMode() {
        AppSettings.chatgptAccountMode = chatgptMode
        Task { await scheduler.refresh() }
    }

    @ViewBuilder
    private func sessionControls(_ product: LoginProduct, stored: String) -> some View {
        let urls = sessionURLs(for: product)
        let usable = urls.contains { product.session.header(from: stored, for: $0) != nil }
        Button("Log in to \(product.session.origin.rawValue)…") { loginSheet = product }
            .disabled(removingSession != nil)
        LabeledContent("Status", value: stored.isEmpty ? "Not connected" : usable ? "Connected" : "Reconnect required")
        SecureField("Session cookie", text: Binding(
            get: { sessionDrafts[product, default: ""] },
            set: { sessionDrafts[product] = $0 }
        ), prompt: Text("Paste name=value"))
        .onSubmit { saveManualSession(for: product) }
        .disabled(removingSession != nil)
        if !stored.isEmpty {
            Button("Remove session", role: .destructive) {
                guard saveSession(nil, for: product) else { return }
                removingSession = product
                Task {
                    await product.clearLegacyLoginState()
                    removingSession = nil
                }
            }
            .disabled(removingSession != nil)
        }
        if let error = sessionErrors[product] {
            Text(error).foregroundStyle(.secondary)
        }
    }

    private func sessionURLs(for product: LoginProduct) -> [URL] {
        let provider = product.session
        if product == .claude {
            if !claudeUsageEndpointOverride.isEmpty {
                return [(try? provider.origin.request(path: claudeUsageEndpointOverride))?.url].compactMap { $0 }
            }
            if !claudeOrgId.isEmpty {
                return [(try? ClaudePersonalFetcher.usageRequest(orgId: claudeOrgId))?.url].compactMap { $0 }
            }
        }
        return [(try? provider.origin.request(path: provider.entryPath))?.url].compactMap { $0 }
    }

    private func saveClaudePath() {
        let path = claudeUsageEndpointOverride
        guard path.isEmpty || (try? CredentialOrigin.claude.request(path: path)) != nil else {
            claudePathError = "Enter a relative path starting with /api/."
            return
        }
        claudePathError = CredentialStore.set(path, for: .claudeUsageEndpointOverride)
            ? nil : "Could not save the usage path to Keychain."
    }

    private func saveManualSession(for product: LoginProduct) {
        guard let draft = sessionDrafts[product], !draft.isEmpty else { return }
        guard let credential = product.session.manualCredential(draft) else {
            sessionErrors[product] = "Paste the provider’s session cookie as name=value."
            return
        }
        _ = saveSession(credential, for: product)
    }

    @discardableResult
    private func saveSession(_ credential: String?, for product: LoginProduct) -> Bool {
        guard CredentialStore.set(credential, for: product.key) else {
            sessionErrors[product] = credential == nil
                ? "Could not remove the session from Keychain." : "Could not save the session to Keychain."
            return false
        }
        switch product {
        case .claude: claudeSessionCookie = credential ?? ""
        case .chatgpt: chatgptSessionCookie = credential ?? ""
        }
        sessionDrafts[product] = nil
        sessionErrors[product] = nil
        Task { await scheduler.refresh() }
        return true
    }

    private func persistClaude() {
        saveManualSession(for: .claude)
        CredentialStore.set(claudeOrgId, for: .claudeOrgId)
        saveClaudePath()
        CredentialStore.set(claudeAnalyticsApiKey, for: .claudeAnalyticsApiKey)
    }

    private func persistChatGPT() {
        saveManualSession(for: .chatgpt)
        CredentialStore.set(openaiAdminApiKey, for: .openaiAdminApiKey)
    }
}
