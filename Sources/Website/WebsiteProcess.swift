import Darwin
import Foundation
import IOKit.pwr_mgt

/// The copy of a site as a process of its own: it lasts hours, and its pictures need a main thread that is
/// not the app's. Measured on macOS 27: it goes on when the app quits or restarts after an update.
enum WebsiteProcess {
    enum Request: Equatable {
        case copy, resume, acceptDrop
        /// The one launchd could not start: same rules (wall power, turn of the site), same notifications.
        case catchUp

        func arguments(_ name: String) -> [String] {
            switch self {
            case .copy: return ["website", "backup", name]
            case .resume: return ["website", "backup", name, "--resume"]
            case .acceptDrop: return ["website", "accept-drop", name]
            case .catchUp: return ["website", "backup", name, "--scheduled"]
            }
        }
    }

    /// Starts this same program; returns the process. `ended` gets the exit code and what went to stderr.
    typealias Launch = (_ arguments: [String], _ ended: @escaping (Int32, String) -> Void) throws -> Int32

    static func launch(_ arguments: [String], ended: @escaping (Int32, String) -> Void) throws -> Int32 {
        try run(URL(fileURLWithPath: ScheduleManager.binaryPath), arguments, logs: URL(fileURLWithPath: AppIdentity.dataDir), ended: ended)
    }

    /// The preview of a copy; it ends with the app. `opened` gets its address.
    typealias Preview = (_ arguments: [String], _ opened: @escaping (URL) -> Void, _ ended: @escaping (Int32, String) -> Void) throws -> Int32

    static func preview(_ arguments: [String], opened: @escaping (URL) -> Void, ended: @escaping (Int32, String) -> Void) throws -> Int32 {
        try run(URL(fileURLWithPath: ScheduleManager.binaryPath), arguments + ["--parent", String(getpid())], logs: URL(fileURLWithPath: AppIdentity.dataDir),
                said: { if let address = address(in: $0) { opened(address) } }, ended: ended)
    }

    /// Only an address of this Mac: it is given to the browser.
    static func address(in text: String) -> URL? {
        text.range(of: "http://127\\.0\\.0\\.1:[0-9]{1,5}/", options: .regularExpression).flatMap { URL(string: String(text[$0])) }
    }

    /// Output goes to the logs of the scheduled copies, not to a pipe: the app may quit first. With `said`
    /// it goes there, all that was written so far each time.
    static func run(_ program: URL, _ arguments: [String], logs: URL, said: ((String) -> Void)? = nil,
                    ended: @escaping (Int32, String) -> Void) throws -> Int32 {
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        let errors = logs.appendingPathComponent("website-error.log")
        func log(_ file: URL) throws -> FileHandle {
            let descriptor = open(file.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
            guard descriptor >= 0 else { throw WebsiteArchiveError.system("open", errno) }
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        let process = Process()
        process.executableURL = program
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let pipe = said.map { _ in Pipe() }
        // Ours are closed as soon as the child has its own: Foundation may keep these objects for good.
        var ours: [FileHandle] = []
        defer { for handle in ours { try? handle.close() } }
        if let pipe, let said {
            ours.append(pipe.fileHandleForWriting)
            var text = Data()
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty, text.count < 65_536 else { handle.readabilityHandler = nil; return }
                text.append(data)
                said(String(decoding: text, as: UTF8.self))
            }
            process.standardOutput = pipe
        } else {
            let output = try log(logs.appendingPathComponent("website.log"))
            ours.append(output)
            process.standardOutput = output
        }
        do {
            let output = try log(errors)
            ours.append(output)
            process.standardError = output
        }
        process.qualityOfService = .utility
        let start = WebsiteTree.regularFileSize(errors.path) ?? 0
        process.terminationHandler = { process in
            pipe?.fileHandleForReading.readabilityHandler = nil
            try? pipe?.fileHandleForReading.close()
            var text = ""
            if let file = try? FileHandle(forReadingFrom: errors) {
                try? file.seek(toOffset: UInt64(start))
                text = String(decoding: (try? file.read(upToCount: 8192)) ?? Data(), as: UTF8.self)
                try? file.close()
            }
            ended(process.terminationReason == .uncaughtSignal ? -process.terminationStatus : process.terminationStatus, readable(text))
        }
        do { try process.run() } catch {
            pipe?.fileHandleForReading.readabilityHandler = nil
            try? pipe?.fileHandleForReading.close()
            throw error
        }
        return process.processIdentifier
    }

    /// Without colours and without the word "Error" of the command line.
    static func readable(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*m", with: "", options: .regularExpression)
            .split(separator: "\n").map { $0.hasPrefix("Error: ") ? String($0.dropFirst(7)) : String($0) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Asks a copy to stop between two requests, with its progress saved. Only a process of this program:
    /// the number comes from a file.
    static func stop(_ pid: Int32) {
        var buffer = [CChar](repeating: 0, count: 4096)
        guard pid > 1, pid != getpid(), proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0,
              URL(fileURLWithPath: String(cString: buffer)).lastPathComponent == AppIdentity.name else { return }
        kill(pid, SIGTERM)
    }

    /// The screen may turn off; the Mac does not fall asleep by itself. Ends with the process in any case.
    static func keepAwake(_ reason: String) -> () -> Void {
        var assertion = IOPMAssertionID(0)
        let result = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                 IOPMAssertionLevel(kIOPMAssertionLevelOn), reason as CFString, &assertion)
        guard result == kIOReturnSuccess else {
            Log.warn("Website: cannot keep the Mac awake (\(result))")
            return {}
        }
        return { IOPMAssertionRelease(assertion) }
    }
}
