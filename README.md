<div align="center">

# Viaduct

A Mac app that turns Chrome extensions into Safari extensions without a terminal, for anyone who moved to Safari and misses an extension that only exists for Chrome.

<img src="https://wodiom.com/viaduct/assets/viaduct-og.jpg" alt="Viaduct converting a Chrome extension into a Safari extension" width="720">

[Download](https://github.com/Wodiom/Viaduct-app/releases/latest) · [Website](https://wodiom.com/viaduct/?utm_source=github&utm_medium=readme&utm_campaign=viaduct)

[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-555?logo=apple)](#requirements)
[![Latest release](https://img.shields.io/github/v/release/Wodiom/Viaduct-app)](https://github.com/Wodiom/Viaduct-app/releases/latest)
[![License: PolyForm Shield 1.0.0](https://img.shields.io/badge/license-PolyForm%20Shield%201.0.0-blue)](LICENSE)

</div>

Dark Reader installed from the Chrome Web Store with the Add to Safari button:

https://github.com/user-attachments/assets/cef7ea0b-70c8-4a4f-ad3b-0b1c0f4d733d

## Install

```sh
brew install --cask magicelk235/magicelklabs/viaduct
```

Or download [Viaduct.dmg](https://github.com/Wodiom/Viaduct-app/releases/latest/download/Viaduct.dmg)
and drag Viaduct to Applications. It's a notarized direct download, and it
updates itself.

## Requirements

- macOS 13 or later, on Apple Silicon or Intel. One universal app covers both,
  so neither chip needs Rosetta.
- Xcode, recommended (free from Apple). With it, extensions stay installed,
  Safari never asks for your password, and Viaduct can install them on an
  iPhone or iPad. It has to be the full Xcode, since Apple ships the Safari
  packager with Xcode only, not with the Command Line Tools.

  Without Xcode, Viaduct installs each extension as a Safari temporary
  extension, and a background helper adds it back every time Safari opens,
  entering your Mac password if you saved it in Viaduct. Extensions that save
  files or talk to an app on your Mac lose those parts.
- An internet connection the first time you open it.

You don't need Node.js or a terminal.

## What it does

- Pick a `.zip`, a `.crx`, or an unpacked extension folder, then hit convert.
- **Import from Chrome.** Lists the extensions installed in Chrome, Brave, Edge,
  Arc, Vivaldi and Opera (every profile, including ones loaded unpacked) and
  converts the ones you tick.
- **Install from the Chrome Web Store.** An Add to Safari button on the store
  page downloads the extension and converts it.
- **Signing is automatic** with Xcode. Viaduct uses the Apple account signed in
  to it and prefers a paid developer team over a personal one when you have
  both.
- **Bring settings over from Chrome.** The Safari version starts with the
  settings the extension had in Chrome.
- **iPhone and iPad.** With a license and Xcode, converted extensions also go to
  Safari on your iPhone or iPad, and Viaduct keeps them up to date.
- **Official Safari versions.** When the maker already publishes the extension
  for Safari (1Password, Bitwarden, AdGuard, Dark Reader and a few dozen more),
  the app says so and links to it. Installs from the store page ask first.
- **Won't-work check.** Before you spend a conversion, the app tells you about
  problems Safari won't accept.
- **Convert several at once**, move your extensions to another Mac, and use
  Viaduct from the Shortcuts app.

| Pick an extension | Convert | Ready in Safari |
| --- | --- | --- |
| <img src="https://github.com/user-attachments/assets/0e6ab448-c912-4605-ad43-5fe274ed66ec" alt="Viaduct with an extension picked" width="280"> | <img src="https://github.com/user-attachments/assets/d60716d6-7623-44a6-a784-af8825f629ea" alt="Viaduct converting the extension" width="280"> | <img src="https://github.com/user-attachments/assets/811b1380-a0ef-4b40-82c8-fe896aeaa4ee" alt="Viaduct after a successful conversion" width="280"> |

## Free and licensed

On the free plan, Viaduct removes a converted extension 7 days after converting
it, with reminders 3 days and 1 day before. A license keeps them, including
ones converted before activating. Extensions converted before this limit
existed are kept. Installing on an iPhone or iPad needs a license.

## Details

- **First-launch setup.** A fresh install opens on a short setup: install or
  finish Xcode and sign in to it with an Apple ID, or continue without Xcode;
  let Viaduct read your browsers; and (optionally) turn on the Add to Safari
  button. If you skipped setup, the message Viaduct shows when Xcode is missing
  offers the same two choices: set up Xcode, or Continue Without Xcode.
  Continuing without Xcode asks for Accessibility access and offers to save
  your Mac password. Setup ends by offering to import your browser extensions.
  Settings → General → Run Setup Again repeats it.
- **Import from Chrome** converts the ticked extensions one after another. Open
  it from File → Import from Chrome… (⇧⌘I) or the last step of setup.
- **Store installs** go through the
  `viaduct://install?id=<ID>&name=<NAME>` URL scheme. The app downloads the
  `.crx` and converts it. Pass `name` if you want the finished app named after
  the store listing rather than the extension's random-looking ID. Names written
  as Chrome `__MSG_` i18n keys get resolved out of `_locales`. Any page or app
  can open these links, so Viaduct asks before it installs or removes anything,
  unless the click came from its own Add to Safari or Remove from Safari button.
- **Won't-work check.** As soon as you pick an extension, the app checks it
  for problems Safari won't accept, like a file the manifest names but the
  package doesn't have. Warnings that might not matter stay out of it. Ad
  blockers built on blocking `webRequest` convert without a warning: they
  install and hide page elements, but Safari won't let them block requests.
- **Settings carry-over** reads the extension's saved `chrome.storage.local`
  and `storage.sync` out of the browser profile and seeds them into the Safari
  version the first time it runs, as long as the Safari copy has no settings of
  its own yet.
- **Convert several at once.** Drop or pick more than one extension and they
  convert in a queue.
- **iPhone and iPad.** Use the phone button next to an extension in
  Settings → Extensions, or tick a device under "Install every extension on"
  so every extension you convert goes there automatically (it's also the last
  step of setup). When the Mac copy updates, the device gets the new version,
  and with a free Apple account, whose apps stop opening after 7 days, Viaduct
  renews them before they run out. The device has to be paired with this Mac,
  have Developer Mode on, and be unlocked and in reach (cable or the same
  Wi-Fi) when Viaduct gets to it. A free account allows 3 of these apps on a
  device. Turn each extension on in Settings › Apps › Safari › Extensions on
  the device.
- **Move to another Mac.** Settings → Move to another Mac exports your converted
  extensions to a zip. Importing it on the other Mac converts them all again on
  that Mac.
- **Without Xcode.** Each extension is a Safari temporary extension, and
  Viaduct, running in the background as a login item, adds it back every time
  Safari opens. Saving your Mac password is optional; it lets Viaduct fill in
  Safari's prompt. The password stays in your login keychain as "Viaduct Safari
  unlock", which only Viaduct can read, and it never leaves
  your Mac. On macOS 27, Viaduct needs to be added under Privacy & Security →
  System & App Protection Override with Override System Protections picked,
  since it sends real clicks to Safari. It uses that only in Safari's Settings
  window, to fill the password prompt, click Add Temporary Extension and pick
  the extension's folder. Remove the saved password under Settings → Extensions
  → Without Xcode. Deleting Viaduct leaves it in the keychain until you remove
  it there. Once Xcode is installed, Viaduct offers to rebuild the extensions
  with it; their saved settings don't come along.
- **Shortcuts.** Convert Chrome Extension and List Converted Extensions show up
  in the Shortcuts app.
- **When a conversion fails**, the error offers Try again, Report this issue,
  and a copy of the CLI's full log.
- **Problem reports from inside the app.** "Report this issue" opens a sheet
  with the extension, versions and the end of the log already attached. The
  report goes privately to the developer, with an optional email for a reply,
  and no GitHub account is needed. A converted extension that misbehaves gets a
  Report a Problem button in its history sheet.

### How it runs

Viaduct is a native SwiftUI app wrapped around the
[`@wodiom/viaduct`](https://github.com/Wodiom/Viaduct-CLI) CLI. Anyone who wants
every CLI flag can run the CLI directly.

The CLI isn't baked into the app. Viaduct downloads `@wodiom/viaduct` from npm
the first time you open it, keeps it in Application Support, and checks on
every later launch whether a newer one has shipped. An app build from six months
ago still converts with today's engine, and you never press anything to make
that happen. The first download takes a couple of seconds, and after that the
only thing Viaduct goes online for is checking whether a newer one has shipped.

The app carries its own self-contained `node` in `Contents/Resources/bin/`, a
universal binary like the app itself, and falls back to a system `node` only if
that one has somehow gone missing. Signed builds need Xcode because
`safari-web-extension-packager` and `xcodebuild` come from it, so there's no
bundling around it. Without Xcode, the CLI's `--temp-load` stages the
extension, and Viaduct's background helper (Viaduct run by launchd as
`Viaduct --agent`) loads it through Safari Settings → Developer → Add Temporary
Extension.

The app isn't sandboxed. It shells out to `node`, `xcodebuild`, `lsregister`,
and `open`, and its background helper drives Safari through Accessibility, all
of which the macOS App Sandbox blocks, so it ships unsandboxed
and can't be a Mac App Store app. It's distributed as a notarized direct
download.

## Feedback

Use Report this issue inside the app, or
[open an issue](https://github.com/Wodiom/Viaduct-app/issues/new/choose). Fixes
are welcome as pull requests; see [CONTRIBUTING.md](CONTRIBUTING.md).

## License

PolyForm Shield 1.0.0 — free to use and modify; you can't use it to build a
competing product. See [LICENSE](LICENSE).
