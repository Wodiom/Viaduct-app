# Contributing

## Reporting a bug

The easiest way is Report this issue inside Viaduct. It attaches the extension,
the versions and the end of the log, and no GitHub account is needed. You can
also [open an issue](https://github.com/Wodiom/Viaduct-app/issues/new/choose)
here.

Include your Viaduct and macOS versions, the extension (a Chrome Web Store link
or its name), what you expected and what happened.

If the problem is in the conversion itself and you can reproduce it with the
command-line tool, report it on [Viaduct CLI](https://github.com/Wodiom/Viaduct-CLI)
instead. The app runs the same converter.

## Building

You need macOS 13 or later and a full Xcode install.

```sh
./build.sh
```

The Xcode project is generated from `project.yml`, so make project changes
there and run [XcodeGen](https://github.com/yonaskolb/XcodeGen)
(`xcodegen generate`) afterwards.

`build.sh` builds a universal Release build, signs it with your Apple
Development identity and installs it to `/Applications` for local testing.

## Pull requests

Pull requests that fix a bug are welcome. Keep each one to a single fix and add
a test under `Tests/` when the bug can be reproduced. For larger changes or new
features, open an issue first.

## License

Viaduct is released under the [PolyForm Shield License 1.0.0](LICENSE). By
contributing you agree that your contribution is licensed the same way.
