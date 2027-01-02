import Darwin
import Foundation
import MachO
import PersonaStackCore

private func argument(_ name: String) -> String? {
    guard let index = CommandLine.arguments.firstIndex(of: name), index + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[index + 1]
}

// Use the running helper's actual enclosing app, even for a CLI invocation through a symlink.
private func identity() throws -> (URL, DesktopBuild) {
    var size = UInt32(MAXPATHLEN)
    var path = [CChar](repeating: 0, count: Int(size))
    guard _NSGetExecutablePath(&path, &size) == 0 else { throw LocalSessionError.invalidRequest }
    let executable = URL(fileURLWithFileSystemRepresentation: path, isDirectory: false, relativeTo: nil)
        .resolvingSymlinksInPath()
    let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let identifier = Bundle(url: app)?.bundleIdentifier,
          let build = DesktopBuild(rawValue: identifier) else { throw LocalSessionError.invalidRequest }
    return (executable, build)
}

private func run() async throws {
    guard let connectionID = argument("--connection") else { throw LocalSessionError.invalidRequest }
    let (executable, build) = try identity()
    let credential = try HarnessActivityKeychain(build: build).read(connectionID)
    guard credential.routingEnabled else { return }
    let store = HarnessHookState(root: build.supportDirectory.appendingPathComponent("HarnessActivity"))
    if let sessionID = argument("--renew"), let runID = argument("--run") {
        var renewal = HarnessActivityRenewal(leaseStartedAt: Date())
        while true {
            try await Task.sleep(for: .seconds(15))
            guard try await renewal.step(store: store, connectionID: connectionID, sessionID: sessionID, runID: runID, report: { state, sequence in
                try await HarnessActivityReporter.report(credential, sessionID: sessionID, runID: runID, state: state, sequence: sequence)
            }) else { return }
        }
    }
    guard let event = argument("--event") else { throw LocalSessionError.invalidRequest }
    let input = try HarnessHookInput.read(from: .standardInput)
    let runID = try await HarnessHookDispatcher.dispatch(credential, event: event, input: input, store: store) { runID, state, sequence in
        try await HarnessActivityReporter.report(credential, sessionID: input.sessionID, runID: runID, state: state, sequence: sequence)
    }
    if let runID {
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--connection", connectionID, "--renew", input.sessionID, "--run", runID]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
    }
}

// A failed report must never block or fail the user's agent turn. No payload or credential is logged.
do { try await run() } catch { }
