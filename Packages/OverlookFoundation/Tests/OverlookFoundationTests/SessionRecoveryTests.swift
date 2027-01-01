import Foundation
import OverlookFoundation
import Testing

struct SessionRecoveryTests {
    @Test @MainActor
    func backoffSingleLoopAndLifecycle() async throws {
        let objects = [NSObject(), NSObject()]
        let session = ObjectIdentifier(objects[0])
        let nextSession = ObjectIdentifier(objects[1])
        let good = SessionRecovery.Signal(session: session, healthy: true, interrupted: false)
        let lost = SessionRecovery.Signal(session: session, healthy: false, interrupted: true)
        var delays = [Int]()
        let recovery = SessionRecovery { seconds in
            delays.append(seconds)
            try await Task.sleep(for: .milliseconds(5))
        }
        var attempts = 0
        let attempt: @MainActor () async -> SessionRecovery.Result = {
            attempts += 1
            if attempts == 7 { return .attention("Sign in") }
            return .retry
        }
        recovery.update(lost, attempt: attempt)
        try await Task.sleep(for: .milliseconds(15))
        #expect(attempts == 0)
        recovery.update(good, attempt: attempt)
        recovery.update(lost, attempt: attempt)
        recovery.update(lost, attempt: attempt)
        for _ in 0..<200 where recovery.phase != .attention("Sign in") { try await Task.sleep(for: .milliseconds(3)) }
        #expect(delays == [2, 4, 8, 16, 30, 30, 30] && attempts == 7)
        recovery.update(lost, attempt: attempt)
        try await Task.sleep(for: .milliseconds(15))
        #expect(attempts == 7)
        recovery.update(good, attempt: attempt)
        recovery.update(lost, attempt: attempt)
        recovery.update(.init(session: nil, healthy: false, interrupted: false), attempt: attempt)
        try await Task.sleep(for: .milliseconds(15))
        #expect(attempts == 7 && recovery.phase == .idle)
        recovery.update(good, attempt: attempt)
        recovery.update(lost, attempt: attempt)
        recovery.update(.init(session: nextSession, healthy: false, interrupted: true), attempt: attempt)
        try await Task.sleep(for: .milliseconds(15))
        #expect(attempts == 7)
        recovery.update(good, attempt: attempt)
        recovery.update(lost) {
            attempts += 1
            recovery.update(good, attempt: attempt)
            return .negotiating
        }
        for _ in 0..<100 where attempts < 8 { try await Task.sleep(for: .milliseconds(3)) }
        #expect(attempts == 8 && recovery.phase == .idle)
        recovery.stop()
        recovery.prepareForResume(session: nextSession)
        recovery.update(.init(session: nextSession, healthy: false, interrupted: true)) {
            attempts += 1
            return .attention("Sign in")
        }
        for _ in 0..<100 where attempts < 9 { try await Task.sleep(for: .milliseconds(3)) }
        #expect(attempts == 9 && recovery.phase == .attention("Sign in"))
    }

    @Test @MainActor
    func pausedSignalPreservesAttentionBackoffAndArmedState() async throws {
        let session = ObjectIdentifier(NSObject())
        let good = SessionRecovery.Signal(session: session, healthy: true, interrupted: false)
        let lost = SessionRecovery.Signal(session: session, healthy: false, interrupted: true)
        let paused = SessionRecovery.Signal(session: session, healthy: false, interrupted: false, paused: true)

        var delays = [Int]()
        var attempts = 0
        let recovery = SessionRecovery { seconds in
            delays.append(seconds)
            try await Task.sleep(for: .milliseconds(5))
        }

        // Paused before ever becoming healthy does not arm recovery.
        recovery.update(paused) {
            attempts += 1
            return .retry
        }
        recovery.update(lost) {
            attempts += 1
            return .retry
        }
        try await Task.sleep(for: .milliseconds(15))
        #expect(attempts == 0 && recovery.phase == .idle)

        // Reaching .attention is preserved across pause/unpause.
        recovery.update(good) { .retry }
        recovery.update(lost) {
            attempts += 1
            return .attention("Session expired")
        }
        for _ in 0..<100 where recovery.phase != .attention("Session expired") {
            try await Task.sleep(for: .milliseconds(3))
        }
        #expect(attempts == 1 && recovery.phase == .attention("Session expired"))

        recovery.update(paused) {
            attempts += 1
            return .retry
        }
        #expect(recovery.phase == .attention("Session expired"))
        recovery.update(lost) {
            attempts += 1
            return .retry
        }
        try await Task.sleep(for: .milliseconds(15))
        #expect(attempts == 1 && recovery.phase == .attention("Session expired"))

        // Pausing during .attempting cancels the worker without clearing armed state.
        let started = AsyncStream<Void>.makeStream()
        recovery.update(good) { .retry }
        recovery.update(lost) {
            attempts += 1
            started.continuation.yield()
            try? await Task.sleep(for: .seconds(5))
            return .retry
        }
        for await _ in started.stream { break }
        #expect(recovery.phase == .attempting)
        recovery.update(paused) { .retry }
        #expect(recovery.phase == .idle)
        recovery.update(lost) {
            attempts += 1
            return .attention("Recovered check")
        }
        for _ in 0..<100 where recovery.phase != .attention("Recovered check") {
            try await Task.sleep(for: .milliseconds(3))
        }
        #expect(attempts == 3 && recovery.phase == .attention("Recovered check"))

        // Pausing while waiting holds off attempts and keeps backoff intact.
        var waitDelays = [Int]()
        var waitAttempts = 0
        let waitRecovery = SessionRecovery { seconds in
            waitDelays.append(seconds)
            if seconds == 4 {
                try await Task.sleep(for: .milliseconds(30))
            } else {
                try await Task.sleep(for: .milliseconds(5))
            }
        }
        waitRecovery.update(good) { .retry }
        waitRecovery.update(lost) {
            waitAttempts += 1
            return waitAttempts == 2 ? .attention("Done") : .retry
        }
        for _ in 0..<100 where waitRecovery.phase != .waiting(4) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(waitAttempts == 1 && waitRecovery.phase == .waiting(4))
        waitRecovery.update(paused) { .retry }
        try await Task.sleep(for: .milliseconds(50))
        #expect(waitAttempts == 1 && waitRecovery.phase == .waiting(4))
        waitRecovery.update(lost) {
            waitAttempts += 1
            return .attention("Done")
        }
        for _ in 0..<100 where waitRecovery.phase != .attention("Done") {
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(waitAttempts == 2 && waitDelays.filter { $0 > 1 } == [2, 4])
    }
}
