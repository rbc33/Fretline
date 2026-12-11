import Foundation
import WebKit

/// Songsterr rechaza (429) las peticiones que no vienen de un navegador, como las de URLSession o curl.
/// Las hacemos desde un WKWebView oculto con songsterr.com cargado: es WebKit de verdad, con sus
/// cookies, así que Songsterr lo trata igual que a Safari.
@MainActor
final class SongsterrWebFetcher: NSObject, WKNavigationDelegate {
    static let shared = SongsterrWebFetcher()

    private lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        // Que se identifique como Safari (WKWebView no añade «Version/… Safari/…» por sí solo)
        config.applicationNameForUserAgent = "Version/17.0 Safari/605.1.15"
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: config)
        view.navigationDelegate = self
        return view
    }()

    private var ready = false
    private var loading: Task<Void, Never>?
    private var loadContinuation: CheckedContinuation<Void, Never>?

    /// GET desde la página de Songsterr. Devuelve el código HTTP y el cuerpo.
    func fetch(_ url: URL) async throws -> (status: Int, body: String) {
        await ensureLoaded()
        let result = try await webView.callAsyncJavaScript("""
            const r = await fetch(url, { credentials: 'include', headers: { 'Accept': 'application/json' } });
            return { status: r.status, body: await r.text() };
            """, arguments: ["url": url.absoluteString], in: nil, contentWorld: .page)
        guard let dict = result as? [String: Any] else { throw SongsterrError.badResponse("web request") }
        return ((dict["status"] as? NSNumber)?.intValue ?? 0, dict["body"] as? String ?? "")
    }

    /// Vuelve a cargar songsterr.com en la próxima petición (cookies nuevas)
    func reset() {
        ready = false
    }

    private func ensureLoaded() async {
        if ready { return }
        if let loading {
            await loading.value
            return
        }
        let task = Task { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                self.loadContinuation = continuation
                self.webView.load(URLRequest(url: URL(string: "https://www.songsterr.com/")!))
                // No esperamos más de 8 s a que acabe de cargar (anuncios, scripts…)
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(8))
                    self.finishLoading()
                }
            }
            self.ready = true
            self.loading = nil
        }
        loading = task
        await task.value
    }

    private func finishLoading() {
        loadContinuation?.resume()
        loadContinuation = nil
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in self.finishLoading() }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoading() }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finishLoading() }
    }
}
