//
//  Run with scripts/test_upload_timeout.sh; the project has no test target.
//

import Foundation

@main
@MainActor
struct UploadTimeoutTests {
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { print("FAILED: \(message)"); exit(1) }
        print("ok: \(message)")
    }

    static func pause(_ seconds: Double) async throws { try await Task.sleep(for: .seconds(seconds)) }

    static func expires(_ stage: UploadDeadline,
                        _ operation: @escaping @MainActor @Sendable () async throws -> Void) async -> Bool {
        do { try await UploadTimeout.run(within: stage, operation: operation); return false }
        catch { return (error as? URLError)?.code == .timedOut }
    }

    static func main() async throws {
        let slow = ContinuousClock.now
        let sent = try await UploadTimeout.run(within: UploadDeadline(budget: 0.5)) {
            for chunk in 1...6 {
                try await pause(0.25)
                UploadTimeout.deadline?.progressed(bytes: Int64(chunk), of: "a")
            }
            return 6
        }
        check(sent == 6 && ContinuousClock.now - slow > .seconds(1.2), "a slow progressing upload outlasts its budget")

        let polling = try await UploadTimeout.run(within: UploadDeadline(budget: 0.5)) {
            for _ in 1...4 { try await pause(0.25); UploadTimeout.deadline?.progressed() }
            return true
        }
        check(polling, "a conversion reported as running outlasts the budget")

        let stalled = ContinuousClock.now
        check(await expires(UploadDeadline(budget: 0.5)) {
            UploadTimeout.deadline?.progressed(bytes: 1, of: "a")
            try await pause(10)
        }, "a stalled upload expires")
        check(ContinuousClock.now - stalled < .seconds(3), "a stalled upload is cancelled at its budget")

        check(await expires(UploadDeadline(budget: 0.5)) {
            UploadTimeout.deadline?.progressed(bytes: 5, of: "a")
            for resent in 1...5 {
                try await pause(0.2)
                UploadTimeout.deadline?.progressed(bytes: Int64(resent), of: "a")
            }
        }, "re-sent bytes do not extend the budget")

        let expired = UploadDeadline(budget: 0.05)
        try await pause(0.1)
        expired.progressed()
        expired.progressed(bytes: 1, of: "a")
        check(expired.hasExpired, "an expired stage stays expired")
        check(await expires(expired) {}, "an expired stage starts no work")
    }
}
