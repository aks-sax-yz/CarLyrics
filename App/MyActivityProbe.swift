import Foundation
import WebKit

/// Diagnostic (2026-11-28, not for release): does Google's My Activity stamp a YouTube Music play when
/// its music starts? Off screen, the YouTube login's My Activity page loads, and its own requests for
/// activity are caught and replayed every 3 s for a minute after each playback signal. The newest
/// in-range microsecond stamps and the text around the top one go to events.log ("myactivity …"), to
/// compare with the signals and with taps on lines as they're sung. Tokens and request bodies aren't logged.
@MainActor
final class MyActivityProbe: NSObject, WKScriptMessageHandler {
    static let shared = MyActivityProbe()

    private var web: WKWebView?
    private var loadedAt = Date.distantPast
    private var until = Date.distantPast
    private var task: Task<Void, Never>?
    private var last = ""

    private static let url = URL(string: "https://myactivity.google.com/product/youtube?hl=en")!

    /// Catches the page's batchexecute requests (url, body, response) into `window.__clCaps`.
    private static let hook = """
    (() => {
      if (!/myactivity\\.google\\.com$/.test(location.hostname)) return;
      window.__clCaps = [];
      const keep = (url, body, text) => { window.__clCaps.push({url, body: typeof body === 'string' ? body : null, text}); };
      const open = XMLHttpRequest.prototype.open, send = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (m, u) { this.__clUrl = String(u); return open.apply(this, arguments); };
      XMLHttpRequest.prototype.send = function (body) {
        if (this.__clUrl && this.__clUrl.includes('batchexecute')) {
          const url = this.__clUrl;
          this.addEventListener('load', () => { try { keep(url, body, this.responseText); } catch (e) {} });
        }
        return send.apply(this, arguments);
      };
      const f = window.fetch;
      window.fetch = function (input, init) {
        const url = String((input && input.url) || input), p = f.apply(this, arguments);
        if (url.includes('batchexecute')) p.then(r => r.clone().text()).then(t => keep(url, init && init.body, t)).catch(() => {});
        return p;
      };
    })();
    """

    /// The newest stamps from a replay of the request that carried activity, else from the page itself.
    private static let read = """
    const lo = (Date.now() - 6 * 3600e3) * 1000, hi = (Date.now() + 120e3) * 1000;
    const stamps = (text) => {
      const out = [];
      for (const m of text.matchAll(/(?<![0-9])1[78][0-9]{14}(?![0-9])/g)) {
        const v = Number(m[0]);
        if (v >= lo && v <= hi) out.push({v, i: m.index});
      }
      return out.sort((a, b) => b.v - a.v);
    };
    const words = (text, i) => [...text.slice(Math.max(0, i - 500), i + 300).replace(/\\\\+"/g, '"').matchAll(/"(?=([^"\\\\]{3,90})")/g)]
      .map(m => m[1]).filter(x => /^[\\p{L}\\p{N}]/u.test(x) && /[A-Za-z]{2}/.test(x) && !/^https?:|\\/\\/|\\.(com|jpg|png)|^[A-Za-z0-9_\\-]{16,}$|,null|^null/.test(x)).slice(0, 8);
    const caps = window.__clCaps || [];
    const cap = caps.filter(c => c.body && stamps(c.text).length).pop();
    let src = 'page', text = document.documentElement.innerHTML;
    if (cap) {
      const r = await fetch(cap.url, {method: 'POST', credentials: 'include',
        headers: {'Content-Type': 'application/x-www-form-urlencoded;charset=UTF-8'}, body: cap.body});
      text = await r.text();
      src = 'rpc ' + ((cap.url.match(/rpcids=([^&]+)/) || [])[1] || '?') + ' ' + r.status;
    }
    const s = stamps(text);
    const top = [...new Set(s.map(x => x.v))].slice(0, 3);
    return JSON.stringify({src, caps: caps.length, host: location.hostname, top, near: s.length ? words(text, s[0].i) : []});
    """

    /// A playback signal: read for the next minute.
    func kick() {
        until = Date().addingTimeInterval(60)
        guard task == nil else { return }
        task = Task { [weak self] in
            while let self, Date() < self.until {
                await self.step()
                try? await Task.sleep(for: .seconds(3))
            }
            self?.task = nil
        }
    }

    private func step() async {
        if web == nil || Date().timeIntervalSince(loadedAt) > 300 {
            if web == nil {
                let w = SignInWebView.makeWebView(script: Self.hook, userAgent: SignInWebView.safariUserAgent, handler: self)
                w.frame = CGRect(x: 0, y: 0, width: 1024, height: 1400)
                web = w
            }
            web?.load(URLRequest(url: Self.url))
            loadedAt = Date()
            EventLog.log("myactivity load")
            return
        }
        guard let web else { return }
        let started = Date()
        do {
            let result = try await web.callAsyncJavaScript(Self.read, contentWorld: .page) as? String ?? "nil"
            guard result != last else { return }
            last = result
            EventLog.log("myactivity read \(Self.describe(result)) took=\(Int(Date().timeIntervalSince(started) * 1000))ms")
        } catch {
            EventLog.log("myactivity read failed: \(error.localizedDescription)")
        }
    }

    /// The stamps as local times (to the ms), beside the raw JSON's other fields.
    private static func describe(_ json: String) -> String {
        guard let d = json.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return json }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        let top = (o["top"] as? [NSNumber] ?? []).map { f.string(from: Date(timeIntervalSince1970: $0.doubleValue / 1e6)) }
        return "src=\(o["src"] ?? "?") caps=\(o["caps"] ?? "?") host=\(o["host"] ?? "?") top=\(top) near=\(o["near"] ?? [])"
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {}
}
