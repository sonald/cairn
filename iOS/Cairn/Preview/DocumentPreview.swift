import CodeInsightReaderCore
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct DocumentPreview: View {
    let path: String
    let data: Data
    let read: (String) async throws -> Data
    let open: (String) -> Void
    var anchor: String? = nil
    var openAnchor: ((String, String) -> Void)? = nil
    @Environment(\.locale) private var locale
    @AppStorage("readerRevision") private var revision = 0
    @State private var page: String?
    @State private var failed = false

    static func supports(_ path: String) -> Bool {
        let ext = (path as NSString).pathExtension.lowercased()
        return ["md", "markdown", "mdx", "ipynb", "htm", "html", "pdf"].contains(ext)
            || imageType(ext) != nil
    }

    private static nonisolated func imageType(_ ext: String) -> UTType? {
        guard let type = UTType(filenameExtension: ext), type.conforms(to: .image),
              type.preferredMIMEType != nil else { return nil }
        return type
    }

    private var ext: String { (path as NSString).pathExtension.lowercased() }

    var body: some View {
        Group {
            if failed {
                ContentUnavailableView {
                    Label(locale.language.languageCode == "zh" ? "无法预览此文件" : "Cannot preview this file",
                          systemImage: "doc.questionmark")
                }
            } else if ext == "pdf" {
                PDFPreview(data: data)
            } else if let page {
                OfflinePage(path: path, html: page, read: read, open: open,
                            anchor: anchor, openAnchor: openAnchor).id("\(revision):\(anchor ?? "")")
            } else {
                ProgressView()
            }
        }
        .id(path)
        .task(id: "\(revision):\(path)") {
            page = nil
            failed = false
            guard ext != "pdf" else {
                failed = PDFDocument(data: data) == nil
                return
            }
            let markup = await Self.render(data, ext: ext, theme: ReaderTheme(settings: loadReaderSettings()))
            guard !Task.isCancelled else { return }
            failed = markup == nil
            page = markup
        }
    }

    private static nonisolated func render(_ data: Data, ext: String, theme: ReaderTheme) async -> String? {
        let body: String
        let markdown = ["md", "markdown", "mdx", "ipynb"].contains(ext)
        if let mime = imageType(ext)?.preferredMIMEType {
            // WebKit preserves animated frames, pinch zoom and SVG aspect ratios.
            body = "<img class=\"single\" src=\"data:\(mime);base64,\(data.base64EncodedString())\">"
        } else if let source = String(data: data, encoding: .utf8) {
            if ext == "ipynb" {
                body = NotebookMarkdown.markdown(fromNotebook: data).map(MarkdownPage.render)
                    ?? "<pre>\(MarkdownPage.escape(source))</pre>"
            } else {
                body = markdown ? MarkdownPage.render(source) : source
            }
        } else {
            return nil
        }

        func palette(dark: Bool) -> String {
            func color(_ rgb: UInt32) -> String { String(format: "#%06x", rgb) }
            var css = """
            html { color: \(color(theme.foregroundRGB(isDark: dark))); background: \(color(theme.backgroundRGB(isDark: dark))) }
            a, summary::marker { color: \(color(theme.accentRGB(isDark: dark))) }
            """
            if markdown && theme.syntaxFormatting {
                for kind in (UInt8.min...UInt8.max).compactMap(HighlightKind.init(rawValue:)) {
                    css += ".s\(kind.rawValue) { color: \(color(theme.rgb(for: kind, isDark: dark))) }"
                }
            }
            return css
        }

        // Put policy before all user markup. Only Markdown can resolve snapshot
        // images. A standalone HTML document has no access to local resources.
        return """
        <!DOCTYPE html>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none'; style-src 'unsafe-inline'; img-src data: \(markdown ? "cairn-preview:" : "");">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="color-scheme" content="light dark">
        <style>
        body { max-width:48rem; margin:auto; padding:1rem; font:-apple-system-body; line-height:1.5; overflow-wrap:anywhere }
        img { max-width:100%; height:auto }
        img.single { position:fixed; inset:0; margin:auto; width:100%; height:100%; object-fit:contain }
        \(palette(dark: false))
        @media (prefers-color-scheme:dark) { \(palette(dark: true)) }
        summary { padding:.55rem 0; cursor:pointer }
        summary :is(h1,h2,h3,h4,h5,h6) { display:inline }
        blockquote { margin:0; padding-left:1em; border-left:3px solid #8886 }
        pre,code { font-family:ui-monospace; font-size:.9em; background:#8882; border-radius:.4em; padding:.12em .25em }
        pre { overflow:auto; padding:.85em; tab-size:4 }
        table { display:block; overflow:auto; border-collapse:collapse }
        td,th { border:1px solid #8886; padding:.4em .7em }
        th,tr:nth-child(even) { background:#8881 }
        li p { margin:.25em 0 }
        </style>
        \(body)
        """
    }
}

private struct PDFPreview: UIViewRepresentable {
    let data: Data

    final class Coordinator: NSObject, PDFViewDelegate {
        // Never dispatch a document-supplied URL to another app.
        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.delegate = context.coordinator
        view.document = PDFDocument(data: data)
        view.autoScales = true
        return view
    }

    func updateUIView(_ view: PDFView, context: Context) {}
}

private struct OfflinePage: UIViewRepresentable {
    let path: String
    let html: String
    let read: (String) async throws -> Data
    let open: (String) -> Void
    let anchor: String?
    let openAnchor: ((String, String) -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(page: self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.setURLSchemeHandler(context.coordinator, forURLScheme: "cairn-preview")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.allowsLinkPreview = false
        let base = context.coordinator.base
        var target = URLComponents(url: base, resolvingAgainstBaseURL: false)
        target?.fragment = anchor
        view.load(URLRequest(url: target?.url ?? base))
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        let page: OfflinePage
        let base: URL
        private var initial = true
        private var loads: [ObjectIdentifier: Task<Void, Never>] = [:]

        init(page: OfflinePage) {
            self.page = page
            base = URL(string: "cairn-preview://project/")!.appending(path: page.path)
        }

        private func relativePath(_ url: URL) -> String? {
            guard url.scheme == base.scheme, url.host == base.host,
                  url.user == nil, url.password == nil, url.port == nil else { return nil }
            let path = url.path(percentEncoded: false).dropFirst()
            guard !path.contains("\0"), !path.contains("\\"),
                  path.split(separator: "/", omittingEmptySubsequences: false)
                    .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
            return String(path)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if initial, action.navigationType == .other, action.targetFrame?.isMainFrame == true,
               let url = action.request.url, relativePath(url) == page.path {
                initial = false
                decisionHandler(.allow)
                return
            }
            guard action.navigationType == .linkActivated, let url = action.request.url,
                  let path = relativePath(url) else { decisionHandler(.cancel); return }
            if path == page.path, url.fragment != nil {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
                if let anchor = url.fragment(percentEncoded: false), !anchor.isEmpty, let open = page.openAnchor {
                    open(path, anchor)
                } else {
                    page.open(path)
                }
            }
        }

        func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
            if let url = task.request.url, relativePath(url) == page.path {
                let bytes = Data(page.html.utf8)
                task.didReceive(URLResponse(url: url, mimeType: "text/html",
                                            expectedContentLength: bytes.count, textEncodingName: "utf-8"))
                task.didReceive(bytes)
                task.didFinish()
                return
            }
            guard let url = task.request.url, let path = relativePath(url),
                  let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image),
                  let mime = type.preferredMIMEType else {
                task.didFailWithError(URLError(.unsupportedURL))
                return
            }
            let key = ObjectIdentifier(task)
            loads[key] = Task {
                defer { loads[key] = nil }
                do {
                    let bytes = try await page.read(path)
                    guard !Task.isCancelled else { return }
                    task.didReceive(URLResponse(url: url, mimeType: mime,
                                                expectedContentLength: bytes.count, textEncodingName: nil))
                    task.didReceive(bytes)
                    task.didFinish()
                } catch {
                    if !Task.isCancelled { task.didFailWithError(error) }
                }
            }
        }

        func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
            loads.removeValue(forKey: ObjectIdentifier(task))?.cancel()
        }
    }
}
