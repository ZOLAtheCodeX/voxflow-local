import XCTest
@testable import VoxFlowApp

/// User/system cancellation must be classified quietly (no error banner). Both
/// CancellationError (structured-concurrency cancel) and URLError.cancelled (a
/// cancelled URLSession request, e.g. a superseded backend call) count; genuine
/// network failures must NOT, so they still surface to the user.
final class CancellationClassificationTests: XCTestCase {

    func testCancellationErrorIsUserCancellation() {
        XCTAssertTrue(AppCoordinator.isUserCancellation(CancellationError()))
    }

    func testURLErrorCancelledIsUserCancellation() {
        XCTAssertTrue(AppCoordinator.isUserCancellation(URLError(.cancelled)))
    }

    /// Action, skill, and snippet captures short-circuit straight back to idle.
    /// A cancelled one may finish its insertion wait after a newer capture
    /// started; resetting to idle then would make the `.idle` sink clear the
    /// NEW capture's frozen target, focus, and permissions.
    @MainActor
    func testCancelledShortCircuitCaptureNeverResetsANewerCapture() {
        let state = AppState()
        state.sessionState = .recording
        state.recordingDuration = 2.5

        AppCoordinator.finishShortCircuitCapture(state, taskCancelled: true)

        XCTAssertEqual(state.sessionState, .recording)
        XCTAssertEqual(state.recordingDuration, 2.5)
    }

    @MainActor
    func testCompletedShortCircuitCaptureReturnsToIdle() {
        let state = AppState()
        state.sessionState = .inserting
        state.recordingDuration = 2.5

        AppCoordinator.finishShortCircuitCapture(state, taskCancelled: false)

        XCTAssertEqual(state.sessionState, .idle)
        XCTAssertEqual(state.recordingDuration, 0)
    }

    func testGenuineNetworkErrorsAreNotCancellation() {
        XCTAssertFalse(AppCoordinator.isUserCancellation(URLError(.timedOut)))
        XCTAssertFalse(AppCoordinator.isUserCancellation(URLError(.cannotConnectToHost)))
        XCTAssertFalse(AppCoordinator.isUserCancellation(AudioCaptureError.deviceChanged))
    }

    /// Session 29: a mid-capture device change used to discard the whole
    /// dictation with only a transient status line — no insertions.jsonl
    /// receipt, so the loss mode was invisible in the forensics log. The
    /// classifier maps it to an audit reason; quiet cancels and generic
    /// errors stay receipt-less (cancels are deliberate, generic errors
    /// already surface loudly as .error state).
    func testDeviceChangedMapsToAuditReason() {
        XCTAssertEqual(
            AppCoordinator.captureErrorAuditReason(AudioCaptureError.deviceChanged),
            "device_changed")
    }

    func testCancellationAndGenericErrorsGetNoAuditReason() {
        XCTAssertNil(AppCoordinator.captureErrorAuditReason(CancellationError()))
        XCTAssertNil(AppCoordinator.captureErrorAuditReason(URLError(.cancelled)))
        XCTAssertNil(AppCoordinator.captureErrorAuditReason(URLError(.timedOut)))
        XCTAssertNil(AppCoordinator.captureErrorAuditReason(AudioCaptureError.captureNotRunning))
    }

    // MARK: - Device change mid-capture (quick dictation)

    private func pcm(seconds: Double, amplitude: Int16) -> CapturedAudio {
        let samples = [Int16](repeating: amplitude, count: Int(16_000 * seconds))
        return CapturedAudio(
            pcm: samples.withUnsafeBufferPointer { Data(buffer: $0) }, sampleRate: 16_000)
    }

    /// Field receipts (2026-09-05, 09-18, 10-25): a device change discarded
    /// the whole quick dictation although the words before it were buffered.
    func testAudioBufferedBeforeADeviceChangeIsSalvaged() {
        let spoken = pcm(seconds: 4, amplitude: 3_000)
        let salvaged = AppCoordinator.salvageableInterruptedAudio(spoken, eligibleLane: true)
        XCTAssertEqual(salvaged?.pcm, spoken.pcm)
    }

    func testNothingIsSalvagedWithoutUsableAudio() {
        XCTAssertNil(AppCoordinator.salvageableInterruptedAudio(nil, eligibleLane: true))
        XCTAssertNil(AppCoordinator.salvageableInterruptedAudio(
            pcm(seconds: 4, amplitude: 0), eligibleLane: true), "dead air")
        XCTAssertNil(AppCoordinator.salvageableInterruptedAudio(
            pcm(seconds: TranscriptGate.minAudioSeconds / 2, amplitude: 3_000),
            eligibleLane: true), "under the minimum length")
    }

    /// The command lane and calibration must not act on half an utterance.
    func testIneligibleLanesAreNeverSalvaged() {
        XCTAssertNil(AppCoordinator.salvageableInterruptedAudio(
            pcm(seconds: 4, amplitude: 3_000), eligibleLane: false))
    }

    /// The device-change path end to end at the service's state level: the
    /// audio parked by the invalidation is what the salvage returns.
    func testInvalidatedCaptureAudioReachesTheSalvage() {
        var state = AudioCaptureService.State()
        let generation = AudioCaptureService.resetForCapture(state: &state, onCaptureLive: nil)
        let spoken = pcm(seconds: 2, amplitude: 3_000)
        _ = AudioCaptureService.ingest(state: &state, chunk: spoken.pcm, generation: generation)
        AudioCaptureService.invalidate(state: &state)

        let salvaged = AppCoordinator.salvageableInterruptedAudio(
            AudioCaptureService.takeInvalidatedAudio(state: &state), eligibleLane: true)
        XCTAssertEqual(salvaged?.pcm, spoken.pcm)
        XCTAssertNil(AudioCaptureService.takeInvalidatedAudio(state: &state), "returned once")
    }

    /// A salvaged transcript is missing its end, so it is always reviewed.
    func testInterruptedCaptureIsReviewedNeverAutoInserted() {
        for behavior in InsertBehavior.allCases {
            XCTAssertEqual(
                AppCoordinator.insertBehavior(behavior, captureInterrupted: true), .alwaysReview)
            XCTAssertEqual(
                AppCoordinator.insertBehavior(behavior, captureInterrupted: false), behavior)
        }
    }
}
