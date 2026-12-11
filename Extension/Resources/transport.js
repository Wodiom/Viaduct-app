// How the store page talks to the Viaduct app from Safari. content.js knows
// nothing about the browser it runs in; everything browser-specific lives
// here, loaded just before it.
//
// Everything goes content -> background -> native handler -> app (content
// scripts can't message the native side in Safari). Installs and removals end
// as a viaduct:// link the native handler opens: the app runs those straight
// away only when they come from this extension, and asks about any other.
var viaductTransport = {
  browser: 'Safari',

  install(id, name) {
    browser.runtime.sendMessage({ type: 'viaduct-install', id, name }).catch(() => {});
  },

  remove(id) {
    browser.runtime.sendMessage({ type: 'viaduct-remove', id }).catch(() => {});
  },

  progress(id) {
    return browser.runtime.sendMessage({ type: 'viaduct-progress', id });
  },

  installed(id) {
    return browser.runtime.sendMessage({ type: 'viaduct-installed', id });
  },

  doneMessage(state) {
    return 'Enable it in Safari → Settings → Extensions';
  },

  removingMessage: 'Deleting the Safari app',
  removedMessage: 'Gone from Safari',
  removeTimeoutMs: 15000,
};
