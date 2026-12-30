import AppKit
import AuthenticationServices
import TRequestCore

/// OAuth2 系统登录（`ASWebAuthenticationSession`）错误。
enum OAuth2AuthorizerError: Error, LocalizedError {
    case cancelled
    case invalidCallback
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            return L10n.t("已取消 OAuth2 授权", "OAuth2 authorization was cancelled")
        case .invalidCallback:
            return L10n.t("系统没有返回 OAuth2 回调地址", "The system didn't return an OAuth2 callback URL")
        case .failed(let detail):
            return L10n.t("无法完成 OAuth2 系统登录：\(detail)", "Couldn't complete the OAuth2 system sign-in: \(detail)")
        }
    }
}

/// `ASWebAuthenticationSession` 的 AppKit 包装：打开授权页、拦截自定义 scheme 回调（默认 `trequest://oauth/callback`）。
///
/// - `prefersEphemeralWebBrowserSession = true`（不共享 Safari cookie / 登录态）；
/// - 回调地址交给调用方（`OAuth2Callback.parse` 校验 state 并取 code）；
/// - 用户取消 → `OAuth2AuthorizerError.cancelled`；
/// - 只在主线程使用（`@MainActor`）。系统登录窗口本身无法在无 GUI 自动化里验证（只编译推断）。
@MainActor
final class OAuth2Authorizer: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?

    /// 发起一次授权，返回回调 URL；期间本实例必须保持存活（调用方用 `let authorizer = OAuth2Authorizer()` 持有到 await 结束）。
    func authorize(
        authorizationURL: URL,
        callbackURLScheme: String,
        preferEphemeral: Bool = true
    ) async throws -> URL {
        if session != nil {
            session?.cancel()
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            let session = ASWebAuthenticationSession(
                url: authorizationURL,
                callbackURLScheme: callbackURLScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor in
                    self?.finish(callbackURL: callbackURL, error: error)
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = preferEphemeral
            self.session = session
            if !session.start() {
                finish(callbackURL: nil, error: OAuth2AuthorizerError.failed(
                    L10n.t("系统没有启动登录窗口", "The system sign-in window couldn't be opened")
                ))
            }
        }
    }

    /// 取消正在等待的授权。
    func cancel() {
        session?.cancel()
    }

    private func finish(callbackURL: URL?, error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        session = nil
        if let error {
            let nsError = error as NSError
            if nsError.domain == ASWebAuthenticationSessionErrorDomain,
               nsError.code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                continuation.resume(throwing: OAuth2AuthorizerError.cancelled)
            } else {
                continuation.resume(throwing: OAuth2AuthorizerError.failed(error.localizedDescription))
            }
            return
        }
        guard let callbackURL else {
            continuation.resume(throwing: OAuth2AuthorizerError.invalidCallback)
            return
        }
        continuation.resume(returning: callbackURL)
    }

    /// 系统登录窗口挂在当前 key window（没有就取第一个窗口 / 新建一个锚点）。
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        if let key = NSApp.keyWindow { return key }
        if let main = NSApp.mainWindow { return main }
        if let first = NSApp.windows.first { return first }
        return NSWindow()
    }
}
