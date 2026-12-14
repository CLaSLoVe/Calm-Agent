import AppKit
import Security

// launchd can reuse the XPC broker. Only its authenticated, single-use child touches the selection.
private enum SelectionWorker {
    static func run() -> Never {
        let args = CommandLine.arguments
        let parent = getppid()
        var code: SecCode?
        var requirement: SecRequirement?
        guard args.count == 3, let pid = pid_t(args[2]), pid > 0, parent > 1,
              let rule = SelectionServiceIdentity.requirement(for: SelectionServiceIdentity.service),
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement,
              SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: parent] as CFDictionary, [], &code) == errSecSuccess,
              let code, SecCodeCheckValidity(code, [], requirement) == errSecSuccess, getppid() == parent else { exit(2) }
        let result: AXSelection.Result
        if !AXIsProcessTrusted() {
            result = .init(reason: "accessibility_unavailable")
        } else if args[1] == "--verify" {
            let sample = AXSelection.read(expected: pid) { pid }
            result = .init(reason: sample.text == SelectionServiceIdentity.sample ? "matched" : sample.reason)
        } else {
            result = AXSelection.read(expected: pid) { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        }
        guard let data = try? JSONEncoder().encode(result) else { exit(3) }
        FileHandle.standardOutput.write(data)
        exit(0)
    }

    static func capture(_ pid: pid_t, verify: Bool = false) -> (AXSelection.Result, pid_t) {
        let child = Process()
        let output = Pipe()
        child.executableURL = Bundle.main.executableURL
        child.arguments = [verify ? "--verify" : "--read", String(pid)]
        child.standardOutput = output
        child.standardInput = FileHandle.nullDevice
        let failed = AXSelection.Result(reason: "reader_unavailable")
        do { try child.run() } catch { return (failed, 0) }
        let timeout = DispatchWorkItem { if child.isRunning { child.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.1, execute: timeout)
        defer { timeout.cancel() }
        // Drain before waiting so long multilingual selections cannot fill the pipe and deadlock.
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        guard child.terminationStatus == 0 else {
            return (.init(reason: child.terminationReason == .uncaughtSignal ? "timeout" : "reader_unavailable"), 0)
        }
        return ((try? JSONDecoder().decode(AXSelection.Result.self, from: data)) ?? failed, child.processIdentifier)
    }
}

private final class Reader: NSObject, SelectionServiceProtocol {
    private let caller: pid_t
    init(caller: pid_t) { self.caller = caller }

    func accessibility(prompt: Bool, reply: @escaping (Bool) -> Void) {
        guard prompt else { reply(AXIsProcessTrusted()); return }
        reply(AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary))
    }

    func readSelection(frontmostPID pid: Int32, reply: @escaping (Bool, String?, String) -> Void) {
        guard AXIsProcessTrusted() else { reply(false, nil, "accessibility_unavailable"); return }
        guard pid > 0, pid != caller, pid != getpid() else { reply(true, nil, "invalid_target"); return }
        let (result, _) = SelectionWorker.capture(pid)
        reply(result.reason != "accessibility_unavailable", result.text, result.reason)
    }

    // Only the caller's fixed fixture can bypass the foreground check. No text is returned.
    func verifySelection(reply: @escaping (Bool, Bool, Int32) -> Void) {
        let (result, worker) = SelectionWorker.capture(caller, verify: true)
        reply(result.reason != "accessibility_unavailable", result.reason == "matched", worker)
    }
}

private final class Service: NSObject, NSXPCListenerDelegate {
    let requirement = SelectionServiceIdentity.requirement(for: SelectionServiceIdentity.host)

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let requirement else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: SelectionServiceProtocol.self)
        connection.exportedObject = Reader(caller: connection.processIdentifier)
        connection.resume()
        return true
    }
}

if CommandLine.arguments.count > 1 { SelectionWorker.run() }
private let service = Service()
private let listener = NSXPCListener.service()
listener.delegate = service
listener.resume()
