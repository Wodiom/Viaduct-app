import JavaScriptCore
import XCTest
@testable import Viaduct

final class StoreButtonAddonTests: XCTestCase {
    func appex(_ name: String) -> URL {
        Bundle.main.builtInPlugInsURL!.appendingPathComponent("ViaductExtension.appex/Contents/Resources/\(name)")
    }

    func test_sharedPageScriptNamesNoBrowser() throws {
        let js = try String(contentsOf: appex("content.js"))
        for s in ["Add to Safari", "Remove from Safari", "add to safari", "remove from safari",
                  "Gone from Safari", "the Safari app", "Safari →", "viaduct://", "browser.runtime"] {
            XCTAssertFalse(js.contains(s), "content.js still has \(s)")
        }
    }

    func test_safariLoadsItsTransportFirst() throws {
        let m = try JSONSerialization.jsonObject(with: Data(contentsOf: appex("manifest.json"))) as! [String: Any]
        let cs = (m["content_scripts"] as! [[String: Any]])[0]
        XCTAssertEqual(cs["js"] as? [String], ["transport.js", "content.js"])
    }

    // MARK: - Safari scripts, run in JavaScriptCore against a fake `browser`

    /// A context with a `browser.runtime` that records what the scripts send.
    /// `sendNativeMessage` resolves with `nativeReply`, or rejects when it's a string.
    func context(nativeReply: Any = ["installed": true]) -> JSContext {
        let ctx = JSContext()!
        ctx.exceptionHandler = { _, e in XCTFail("JS threw: \(e?.toString() ?? "?")") }
        ctx.setObject(nativeReply, forKeyedSubscript: "nativeReply" as NSString)
        ctx.evaluateScript("""
            var sent = [], native = [], listener = null;
            var browser = { runtime: {
              sendMessage(m) { sent.push(m); return Promise.resolve({ state: 'idle' }); },
              sendNativeMessage(host, m) {
                native.push({ host, m });
                return typeof nativeReply === 'string' ? Promise.reject(new Error(nativeReply))
                                                       : Promise.resolve(nativeReply);
              },
              onMessage: { addListener(f) { listener = f; } },
            } };
            """)
        return ctx
    }

    func json(_ ctx: JSContext, _ expression: String) -> String {
        ctx.evaluateScript("JSON.stringify(\(expression))").toString()
    }

    func test_safariBackgroundNamesTheExtensionInAProgressPoll() throws {
        let ctx = context()
        ctx.evaluateScript(try String(contentsOf: appex("background.js")))
        ctx.evaluateScript("""
            native = [];
            listener({ type: 'viaduct-progress', id: 'abcdefghijklmnopabcdefghijklmnop' }, {}, () => {});
            """)
        XCTAssertEqual(json(ctx, "native"), """
            [{"host":"com.magicelk235.viaduct.Extension","m":{"type":"progress","id":"abcdefghijklmnopabcdefghijklmnop"}}]
            """)
    }

    func test_safariTransportNamesTheExtensionInAProgressPoll() throws {
        let ctx = context()
        ctx.evaluateScript(try String(contentsOf: appex("transport.js")))
        ctx.evaluateScript("viaductTransport.progress('abcdefghijklmnopabcdefghijklmnop')")
        XCTAssertEqual(json(ctx, "sent"), #"[{"type":"viaduct-progress","id":"abcdefghijklmnopabcdefghijklmnop"}]"#)
    }

    /// The app only trusts Add and Remove clicks that reach it through the
    /// extension's native handler. A page-opened viaduct:// link would make
    /// every store click ask first.
    func test_safariAddAndRemoveGoThroughTheNativeHandler() throws {
        let ctx = context(nativeReply: ["ok": true])
        ctx.evaluateScript(try String(contentsOf: appex("transport.js")))
        ctx.evaluateScript(try String(contentsOf: appex("background.js")))
        ctx.evaluateScript("""
            native = [];
            viaductTransport.install('abcdefghijklmnopabcdefghijklmnop', 'Dark Reader');
            viaductTransport.remove('abcdefghijklmnopabcdefghijklmnop');
            sent.forEach(m => listener(m, {}, () => {}));
            """)
        XCTAssertEqual(json(ctx, "native.map(n => n.m)"), """
            [{"type":"install","id":"abcdefghijklmnopabcdefghijklmnop","name":"Dark Reader"},\
            {"type":"remove","id":"abcdefghijklmnopabcdefghijklmnop"}]
            """)
    }

    // MARK: - The shared page script against an unreachable app

    /// content.js loaded with a stub DOM and a transport whose installed() answers `installedReply`.
    /// The page's own painting and timers are swapped for recorders.
    func pageScript(installedReply: String) throws -> JSContext {
        let ctx = JSContext()!
        ctx.exceptionHandler = { _, e in XCTFail("JS threw: \(e?.toString() ?? "?")") }
        ctx.evaluateScript("""
            var location = { href: 'https://chromewebstore.google.com/', pathname: '/' };
            var window = { location };
            var document = { body: null, addEventListener() {} };
            var viaductTransport = {
              browser: 'Safari', remove() {}, removingMessage: 'Removing', removedMessage: 'Gone',
              removeTimeoutMs: 30000, installed() { return Promise.resolve(\(installedReply)); },
            };
            """)
        ctx.evaluateScript(try String(contentsOf: appex("content.js")))
        ctx.evaluateScript("""
            var states = [], timers = 0;
            apply = function () {}; renderProgress = function () {};
            setState = function (title) { states.push(title); };
            setTimeout = function () { timers++; };
            """)
        return ctx
    }

    func test_pageNeverCachesAnUnreachableAppAsNotInstalled() throws {
        for reply in ["{ installed: false, state: 'unreachable' }", "{ installed: false, error: 'no host' }"] {
            let ctx = try pageScript(installedReply: reply)
            ctx.evaluateScript("refreshInstalled('abcdefghijklmnopabcdefghijklmnop')")
            XCTAssertFalse(ctx.evaluateScript("installedById.has('abcdefghijklmnopabcdefghijklmnop')").toBool(), reply)
        }
        let ctx = try pageScript(installedReply: "{ installed: false }")
        ctx.evaluateScript("refreshInstalled('abcdefghijklmnopabcdefghijklmnop')")
        XCTAssertEqual(json(ctx, "installedById.get('abcdefghijklmnopabcdefghijklmnop')"), "false")
    }

    func test_removeNeverReportsRemovedWhileTheAppIsUnreachable() throws {
        for reply in ["{ installed: false, state: 'unreachable' }", "{ installed: false, error: 'no host' }"] {
            let ctx = try pageScript(installedReply: reply)
            ctx.evaluateScript("removeViaduct('abcdefghijklmnopabcdefghijklmnop', null)")
            XCTAssertEqual(json(ctx, "states"), #"["Removing…"]"#, reply)
            XCTAssertFalse(ctx.evaluateScript("installedById.has('abcdefghijklmnopabcdefghijklmnop')").toBool(), reply)
        }
        let ctx = try pageScript(installedReply: "{ installed: false }")
        ctx.evaluateScript("removeViaduct('abcdefghijklmnopabcdefghijklmnop', null)")
        XCTAssertEqual(json(ctx, "states"), #"["Removing…","Removed ✓"]"#)
    }

    /// The One Google bar shows "Choose Chrome, the browser built by Google" in a
    /// cross-origin ogs.google.com iframe it names "callout". The frame itself has
    /// to go, since its contents can't be reached from the page.
    func test_oneGoogleBarChromeCalloutIsHidden() throws {
        let ctx = try pageScript(installedReply: "{ installed: false }")
        ctx.evaluateScript("""
            var callout = { tagName: 'IFRAME', name: 'callout', style: { display: '' } };
            document.querySelectorAll = function (sel) {
              return /^iframe\\[name="callout"\\]$/.test(sel) ? [callout] : [];
            };
            removeChromePromos();
            """)
        XCTAssertEqual(ctx.evaluateScript("callout.style.display").toString(), "none")
    }

    func test_installProgressPollsNameTheExtension() throws {
        let ctx = try pageScript(installedReply: "{ installed: false }")
        ctx.evaluateScript("""
            var polled = [];
            viaductTransport.progress = function (id) { polled.push(id); return new Promise(() => {}); };
            startProgressPolling(null, 'abcdefghijklmnopabcdefghijklmnop');
            """)
        XCTAssertEqual(json(ctx, "polled"), #"["abcdefghijklmnopabcdefghijklmnop"]"#)
    }
}
