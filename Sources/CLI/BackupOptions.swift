import Foundation

struct BackupOptions {
    var scheduled = false
    var cleanup: CleanupConfirmation?

    static func parse(_ arguments: [String]) throws -> BackupOptions {
        var result = BackupOptions()
        var baseline: String?
        var expected: Int64?
        var confirmed = false
        var index = 0
        while index < arguments.count {
            switch arguments[index] {
            case "--scheduled":
                guard !result.scheduled else { throw invalidArguments() }
                result.scheduled = true
            case "--accept-cleanup":
                index += 1
                guard baseline == nil, index < arguments.count,
                      RetentionManager.parseBackupName(arguments[index]) != nil else { throw invalidArguments() }
                baseline = arguments[index]
            case "--expected-files":
                index += 1
                guard expected == nil, index < arguments.count,
                      let count = Int64(arguments[index]), count > 0 else { throw invalidArguments() }
                expected = count
            case "--yes":
                guard !confirmed else { throw invalidArguments() }
                confirmed = true
            default:
                throw invalidArguments()
            }
            index += 1
        }
        if baseline != nil || expected != nil || confirmed {
            guard !result.scheduled, let baseline, let expected, confirmed else { throw invalidArguments() }
            result.cleanup = CleanupConfirmation(baselineSnapshot: baseline, expectedFiles: expected)
        }
        return result
    }

    private static func invalidArguments() -> NSError {
        CLIHandler.err("Usage: backup [--scheduled | --accept-cleanup LAST_COMPLETE --expected-files COUNT --yes]")
    }
}
