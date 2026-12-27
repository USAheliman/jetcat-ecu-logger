// JetTrace RC iPhone app :: WebScreen.swift
//
// The logger's own pages (data/index.html, bundled) in a WKWebView, exactly as in the
// Android app:
//   - the page is served from the app (jcl://app/), never fetched from the logger;
//   - a shim replaces fetch(): each request goes to AppModel.request() and comes back
//     through window.__bleResolve (the same shim as the Android app's, after Malcolm's);
//   - window.AndroidApp is provided too (same name, so the page needs no iPhone version):
//     the few calls that return a value read state the app pushes into window.__jclApp,
//     the rest are messages to AppModel.appCall().
// The JS dialog handling is Malcolm Messiter's RXV2App WebScreen.swift (GPL-3.0-or-later,
// used with his permission).
// GPL-3.0-or-later.

import SwiftUI
import WebKit

struct WebScreen: UIViewRepresentable {
    let model: AppModel

    static func shim(state: String) -> String { """
    (function(){
      if (window.__bleShim) return; window.__bleShim = true;
      window.__blePending = {}; window.__bleSeq = 0;
      window.__bleResolve = function(id, code, type, b64){
        var p = window.__blePending[id]; if(!p) return; delete window.__blePending[id];
        var bytes; try { bytes = Uint8Array.from(atob(b64||''), function(c){return c.charCodeAt(0);}); }
        catch(e){ bytes = new Uint8Array(); }
        p.resolve(new Response(bytes, {status: code||200, headers: {'Content-Type': type||'text/plain'}}));
      };
      window.fetch = function(input, init){
        init = init || {};
        var url = (typeof input === 'string') ? input : (input && input.url) || '';
        var method = (init.method || 'GET').toUpperCase();
        var body = (init.body != null) ? String(init.body) : '';
        var id = ++window.__bleSeq;
        return new Promise(function(resolve, reject){
          window.__blePending[id] = {resolve:resolve, reject:reject};
          try { window.webkit.messageHandlers.ble.postMessage({id:id, method:method, url:url, body:body}); }
          catch(e){ delete window.__blePending[id]; reject(e); }
        });
      };
      window.JCL_IOS = true;
      window.__jclApp = \(state);
      function call(fn, args){ try { window.webkit.messageHandlers.app.postMessage({fn:fn, args:args||[]}); } catch(e){} }
      function st(){ return window.__jclApp || {}; }
      window.AndroidApp = {
        appVersion: function(){ return st().version || '?'; },
        backupStatus: function(){ return JSON.stringify(st().backup || {}); },
        oneDriveStatus: function(){ return JSON.stringify(st().onedrive || {}); },
        home: function(){ call('home'); },
        ownerChanged: function(j){ call('ownerChanged', [String(j)]); },
        checkAppUpdate: function(){ call('checkAppUpdate'); },
        firmwareReleases: function(){ call('firmwareReleases'); },
        firmwareReleasesTest: function(){ call('firmwareReleasesTest'); },
        installFirmware: function(tag, board){ call('installFirmware', [String(tag), String(board)]); },
        backupShare: function(){ call('backupShare'); },
        backupSave: function(){ call('backupSave'); },
        backupRestore: function(){ call('backupRestore'); },
        backupNow: function(){ call('backupNow'); },
        backupAccept: function(){ call('backupAccept'); },
        saveFile: function(name, text){ call('saveFile', [String(name), String(text)]); },
        notes: function(){ return JSON.stringify(st().notes || {}); },
        putNotes: function(j){ call('putNotes', [String(j)]); },
        shareText: function(text){ call('shareText', [String(text)]); },
        copyText: function(text){ call('copyText', [String(text)]); },
        saveFileB64: function(name, b64, mime){ call('saveFileB64', [String(name), String(b64), String(mime||'')]); },
        oneDriveSignIn: function(){ call('oneDriveSignIn'); },
        oneDriveUploadNow: function(){ call('oneDriveUploadNow'); },
        oneDriveSignOut: function(){ call('oneDriveSignOut'); }
      };
    })();
    """ }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(PageScheme(), forURLScheme: "jcl")
        let ucc = cfg.userContentController
        let proxy = WeakHandler(context.coordinator)
        // Demo: the web demo's own shim answers every request from its data.json; the page
        // only needs the "app" channel, for its Exit demo link.
        if !model.demo {
            ucc.addUserScript(WKUserScript(source: Self.shim(state: JSON.text(model.appState())),
                                           injectionTime: .atDocumentStart, forMainFrameOnly: true))
            ucc.add(proxy, name: "ble")
        }
        ucc.add(proxy, name: "app")
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.uiDelegate = context.coordinator
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .systemBackground
        web.allowsBackForwardNavigationGestures = false
        model.web = web
        web.load(URLRequest(url: URL(string: model.demo ? "jcl://app/demo/" : "jcl://app/")!))
        if !model.demo { DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { model.maybeRemind() } }
        return web
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeAllScriptMessageHandlers()
        if coordinator.model.web === uiView { coordinator.model.web = nil }
    }

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        let model: AppModel
        init(model: AppModel) { self.model = model }

        func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let o = message.body as? [String: Any] else { return }
            if message.name == "ble" {
                let id = (o["id"] as? NSNumber)?.intValue ?? 0
                model.request(id: id, method: o["method"] as? String ?? "GET", url: o["url"] as? String ?? "/",
                              body: o["body"] as? String ?? "")
            } else if message.name == "app" {
                model.appCall(o["fn"] as? String ?? "", o["args"] as? [Any] ?? [])
            }
        }

        // Only the app's own page loads; any other link opens nothing.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            decisionHandler(action.request.url?.scheme == "jcl" ? .allow : .cancel)
        }

        // The web content process can be killed by iOS when memory is short: reload.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { webView.reload() }
    }
}

/// WKUserContentController keeps its handlers strongly; this breaks the cycle.
final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ t: WKScriptMessageHandler) { target = t }
    func userContentController(_ ucc: WKUserContentController, didReceive m: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: m)
    }
}

/// Serves the bundled page at jcl://app/ and the demo at jcl://app/demo/ (its page and the
/// data.json its shim reads). Everything else the logger page needs comes through fetch().
final class PageScheme: NSObject, WKURLSchemeHandler {
    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let url = task.request.url ?? URL(string: "jcl://app/")!
        let path = url.path.isEmpty ? "/" : url.path
        var file: URL?, type = "text/html; charset=utf-8"
        switch path {
        case "/", "/index.html":
            file = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web")
        case "/demo", "/demo/", "/demo/index.html":
            file = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "web/demo")
        case "/demo/data.json":
            file = Bundle.main.url(forResource: "data", withExtension: "json", subdirectory: "web/demo")
            type = "application/json"
        default: file = nil
        }
        if let f = file, let data = try? Data(contentsOf: f) {
            let r = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                    headerFields: ["Content-Type": type, "Cache-Control": "no-store"])!
            task.didReceive(r); task.didReceive(data); task.didFinish()
        } else {
            let r = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "text/plain"])!
            task.didReceive(r); task.didReceive(Data("Not found".utf8)); task.didFinish()
        }
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

// WKWebView implements none of the JS dialogs itself - without this, alert() vanishes and
// confirm() returns false (the page's Delete and Restore ask with confirm()). Every handler
// calls its completion exactly once. From Malcolm's RXV2App.
extension WebScreen.Coordinator: WKUIDelegate {
    private func show(_ a: UIAlertController) -> Bool {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive }),
              let root = (scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first)?.rootViewController
        else { return false }
        var top = root
        while let next = top.presentedViewController { top = next }
        top.present(a, animated: true)
        return true
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        if !show(a) { completionHandler() }
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        if !show(a) { completionHandler(false) }
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { [weak a] _ in completionHandler(a?.textFields?.first?.text ?? "") })
        if !show(a) { completionHandler(nil) }
    }
}
