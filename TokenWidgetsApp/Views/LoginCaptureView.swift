import SwiftUI
import WebKit

enum LoginProduct: String, Identifiable {
    case claude
    case chatgpt

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude"
        case .chatgpt: return "ChatGPT"
        }
    }

    var loginURL: URL {
        switch self {
        case .claude: return URL(string: "https://claude.ai/login")!
        case .chatgpt: return URL(string: "https://chatgpt.com/auth/login")!
        }
    }

    var session: PersonalSession { self == .claude ? .claude : .chatgpt }
    var key: CredentialKey { self == .claude ? .claudeSessionCookie : .chatgptSessionCookie }

    @MainActor
    func clearLegacyLoginState() async {
        let store = WKWebsiteDataStore.default()
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let domains = self == .claude ? ["claude.ai"] : ["chatgpt.com", "openai.com"]
        let records = await store.dataRecords(ofTypes: types)
        let vendorRecords = records.filter { record in
            domains.contains { record.displayName == $0 || record.displayName.hasSuffix("." + $0) }
        }
        await store.removeData(ofTypes: types, for: vendorRecords)
        let cookieStore = HTTPCookieStorage.shared
        for cookie in cookieStore.cookies ?? [] {
            let domain = cookie.domain.lowercased()
            if domains.contains(where: { domain == $0 || domain.hasSuffix("." + $0) }) {
                cookieStore.deleteCookie(cookie)
            }
        }
    }
}

/// Hosts the WKWebView and exposes an on-demand session cookie capture, instead of trying to guess the
/// exact moment login finished. Single-page apps like chatgpt.com only fire one full-page
/// "did finish navigating" event; everything after that (including the auth handshake
/// completing) happens client-side with no further signal to hook into. So capture is
/// user-triggered: you click "Continue" once you can see you're actually logged in.
final class LoginWebViewController: NSObject, ObservableObject {
    let webView: WKWebView

    override init() {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
    }

    func load(_ url: URL) {
        webView.load(URLRequest(url: url))
    }

    func captureSession(_ session: PersonalSession, for urls: [URL], completion: @escaping (String?) -> Void) {
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            completion(session.capture(cookies, for: urls))
        }
    }
}

struct LoginWebView: NSViewRepresentable {
    let controller: LoginWebViewController

    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

struct LoginCaptureSheet: View {
    let product: LoginProduct
    let requestURLs: [URL]
    let onCaptured: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = LoginWebViewController()
    @State private var isCapturing = false
    @State private var captureError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Log in to \(product.displayName)")
                    .font(.headline)
                Spacer()
                Button("Cancel") { dismiss() }
            }
            .padding()

            Divider()

            LoginWebView(controller: controller)
                .onAppear { controller.load(product.loginURL) }

            Divider()

            HStack {
                if let captureError {
                    Text(captureError)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button {
                    capture()
                } label: {
                    if isCapturing {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("I'm logged in — Continue")
                    }
                }
                .disabled(isCapturing)
                .keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 480, height: 680)
        .onDisappear { isCapturing = false }
    }

    private func capture() {
        isCapturing = true
        captureError = nil
        controller.captureSession(product.session, for: requestURLs) { credential in
            guard isCapturing else { return }
            isCapturing = false
            guard let credential else {
                captureError = "Finish signing in, then try again."
                return
            }
            guard onCaptured(credential) else {
                captureError = "Could not save the session to Keychain. Try again."
                return
            }
            dismiss()
        }
    }
}
