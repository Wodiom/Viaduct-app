// Heartbeat: Safari only starts this worker while the extension is enabled,
// so one hello per start tells the Viaduct app to stop pointing the user at
// a switch they already flipped. Failure means the app isn't running — fine.
browser.runtime
  .sendNativeMessage('com.magicelk235.viaduct.Extension', { type: 'hello' })
  .catch(() => {});

// Relay: content scripts can't call sendNativeMessage in Safari, so progress
// polls route through here to the native SafariWebExtensionHandler. A poll
// names the extension the page is installing; the app only reports progress
// for the install it's running.
// sendResponse + `return true` (not a returned Promise) — Safari resolves the
// content script's sendMessage() only via sendResponse; a returned Promise can
// leave the caller's await hanging forever.
browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
  if (message && message.type === 'viaduct-progress') {
    browser.runtime
      .sendNativeMessage('com.magicelk235.viaduct.Extension', { type: 'progress', id: message.id })
      .then(sendResponse,
            // Pass the real failure through — the page shows it after repeated
            // misses, which beats debugging a generic "couldn't reach".
            (e) => sendResponse({ state: 'unreachable', error: String((e && e.message) || e) }));
    return true;
  }
  if (message && message.type === 'viaduct-installed') {
    browser.runtime
      .sendNativeMessage('com.magicelk235.viaduct.Extension', { type: 'installed', id: message.id })
      .then(sendResponse,
            (e) => sendResponse({ installed: false, error: String((e && e.message) || e) }));
    return true;
  }
  // The store page's Add and Remove buttons. The page follows the result by
  // polling, so the reply only says whether the app got the link.
  if (message && (message.type === 'viaduct-install' || message.type === 'viaduct-remove')) {
    const type = message.type === 'viaduct-install' ? 'install' : 'remove';
    browser.runtime
      .sendNativeMessage('com.magicelk235.viaduct.Extension', { type, id: message.id, name: message.name })
      .then(sendResponse, (e) => sendResponse({ ok: false, error: String((e && e.message) || e) }));
    return true;
  }
});
