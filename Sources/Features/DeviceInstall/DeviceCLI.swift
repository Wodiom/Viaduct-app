import Foundation

/// A paired iPhone or iPad, as `viaduct --devices --json` lists it.
struct Device: Decodable, Equatable, Identifiable {
    enum Connection: String, Decodable { case usb, wifi, unavailable }

    var udid: String
    var name: String
    var model: String
    var connection: Connection
    /// Only known while the device is connected.
    var locked: Bool?
    var developerMode: Bool?

    var id: String { udid }

    /// Why an install on this device can't start right now, or nil when it can.
    var blocker: DeviceErrorKind? {
        if connection == .unavailable { return .unreachable }
        if locked == true { return .locked }
        if developerMode == false { return .developerModeOff }
        return nil
    }
}

/// The engine's `--result` file: how one install on a device went.
struct InstallResult: Decodable, Equatable {
    struct ResultDevice: Decodable, Equatable {
        var udid: String
        var name: String
    }

    var ok: Bool
    var version: String?
    var account: SigningAccount?
    var profileExpires: Date?
    var errorKind: DeviceErrorKind?
    var error: String?
    var device: ResultDevice?

    static func failed(_ kind: DeviceErrorKind, _ error: String) -> InstallResult {
        InstallResult(ok: false, errorKind: kind, error: error)
    }
}

enum DeviceList: Equatable {
    case devices([Device])
    case failed(String)
}

/// Talks to the engine about devices. Closures rather than methods so the UI
/// tour can swap in devices that aren't there.
struct DeviceCLI {
    var listDevices: @MainActor () async -> DeviceList
    var install: @MainActor (_ record: ConversionRecord, _ udid: String,
                             _ onLine: @escaping (String) -> Void) async -> InstallResult

    static var current = DeviceCLI.live

    static let live = DeviceCLI(
        listDevices: {
            var lines: [String] = []
            let code = await ExtensionUpdater.runCLI(["--devices", "--json"], onLine: { lines.append($0) })
            return parseDevices(lines, exitCode: code)
        },
        install: { record, udid, onLine in
            let resultURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("viaduct-device-\(UUID().uuidString).json")
            defer { try? FileManager.default.removeItem(at: resultURL) }
            var opts = ConvertOptions()
            opts.inputPath = record.sourcePath
            opts.appName = record.resolvedAppName
            opts.useTeam(from: SigningAccount.availableTeams())
            opts.force = true          // advisory issues never block a device install
            let code = await ExtensionUpdater.runCLI(opts.deviceInstallArgs(udid: udid, resultPath: resultURL.path),
                                                     onLine: onLine)
            if let result = readResult(at: resultURL) { return result }
            return .failed(.other, code == -1 ? CLIRunner.RunError.cliNotFound.localizedDescription
                                              : "The install stopped without saying why.")
        }
    )

    /// The JSON the engine printed, past any warning lines before it. On
    /// failure the engine prints `{"error": "…"}` instead of the array.
    static func parseDevices(_ lines: [String], exitCode: Int32) -> DeviceList {
        guard let start = lines.firstIndex(where: { $0.hasPrefix("[") || $0.hasPrefix("{") }) else {
            if exitCode == -1 { return .failed(CLIRunner.RunError.cliNotFound.localizedDescription) }
            return .failed(lines.last { !$0.isEmpty }?.replacingOccurrences(of: "✗ ", with: "")
                           ?? "Couldn't list the devices.")
        }
        let data = Data(lines[start...].joined(separator: "\n").utf8)
        if let devices = try? JSONDecoder().decode([Device].self, from: data) { return .devices(devices) }
        struct Failure: Decodable { var error: String }
        return .failed((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Couldn't list the devices.")
    }

    static func readResult(at url: URL) -> InstallResult? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return decodeResult(data)
    }

    /// The engine writes dates with milliseconds, which `.iso8601` doesn't read.
    static func decodeResult(_ data: Data) -> InstallResult? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            let plain = ISO8601DateFormatter()
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = fractional.date(from: text) ?? plain.date(from: text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                        debugDescription: "Not a date: \(text)"))
            }
            return date
        }
        return try? decoder.decode(InstallResult.self, from: data)
    }
}
