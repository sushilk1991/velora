// Meeting reliability: the system-audio watchdog (V-23), the end hold
// (V-24) and the resume sidecar (V-25). Selftest.run() calls run().
#if !VELORA_DISTRIBUTION
import AVFoundation
import Foundation

enum MeetingReliabilitySelftest {
    static func run() {
        testWatchdogStallRestartAndExhaustion()
        testWatchdogRecovery()
        testEndHold()
        testEndHoldCallSwitch()
        testUserStopBypassesHold()
        testEndReasonPersistence()
        testSidecarAtomicRoundTrip()
        testSidecarPendingDiscovery()
        testSidecarReconcileIdempotent()
        testMergeAudioSegments()
        testAdaptiveWaveformAndDualMeetingBars()
        testBluetoothStereoHFPHelpers()
        testPostCallPageFilteringAndPromotion()
    }

    private static func expect(_ condition: Bool, _ message: String, file: String = #fileID, line: Int = #line) {
        Selftest.expect(condition, message, file: file, line: line)
    }

    private static let t0 = Date(timeIntervalSince1970: 1_700_000_000)

    /// `t0` plus `seconds`.
    private static func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }

    // MARK: - V-23 SystemAudioWatchdog

    private static func testWatchdogStallRestartAndExhaustion() {
        var watchdog = SystemAudioWatchdog()
        expect(watchdog.state == .healthy, "watchdog starts healthy")
        expect(watchdog.poll(at: t0) == .none, "no frames ever seen: nothing to stall yet")
        _ = watchdog.recordFrame(at: t0)
        expect(watchdog.poll(at: at(4.9)) == .none && watchdog.state == .healthy,
               "frames 4.9 s ago are inside the 5 s stall threshold")
        expect(watchdog.poll(at: at(5), recording: false) == .none && watchdog.state == .healthy,
               "not recording: a stall never triggers a restart")
        expect(watchdog.poll(at: at(5)) == .restart(attempt: 1) && watchdog.state == .restarting(attempt: 1),
               "5 s without frames while recording restarts the tap (attempt 1)")
        expect(watchdog.nextRetryAt == at(6), "attempt 1 is judged after its 1 s backoff")
        expect((1...3).map(SystemAudioWatchdog.backoff(forAttempt:)) == [1, 2, 4],
               "backoff doubles per attempt: 1 s, 2 s, 4 s")
        expect(watchdog.poll(at: at(5.5)) == .none, "still inside attempt 1 backoff: no second restart yet")
        expect(watchdog.poll(at: at(6)) == .restart(attempt: 2) && watchdog.nextRetryAt == at(8),
               "attempt 1 produced no frames: attempt 2 after 2 s backoff")
        expect(watchdog.poll(at: at(8)) == .restart(attempt: 3) && watchdog.nextRetryAt == at(12),
               "attempt 2 produced no frames: attempt 3 after 4 s backoff")
        expect(watchdog.statusMessage == "Computer audio reconnecting…", "restarting surfaces a reconnecting status")

        expect(watchdog.poll(at: at(12)) == .lost && watchdog.state == .lost && watchdog.isLost,
               "third failed attempt exhausts restarts: computer audio lost")
        expect(watchdog.statusMessage == "Computer audio lost", "lost surfaces the final status")
        expect(watchdog.poll(at: at(60)) == .none && watchdog.handleStall(at: at(61)) == .none
                   && watchdog.state == .lost,
               "lost is terminal: no infinite restart loop")
        expect(watchdog.recordFrame(at: at(62)) == .lost, "even late frames do not resurrect a lost tap")
        watchdog.reset(at: at(63))
        expect(watchdog.state == .healthy && watchdog.restartAttempt == 0,
               "reset re-arms the watchdog for a new capture")

        // handleStall: the lower layer already proved the stall.
        var forced = SystemAudioWatchdog()
        _ = forced.recordFrame(at: t0)
        expect(forced.handleStall(at: at(1)) == .restart(attempt: 1), "a proven stall skips the timestamp wait")
        expect(forced.handleStall(at: at(1.5)) == .none, "repeated stall reports inside backoff do not burn attempts")
        forced.noteRestartFailed(at: at(2))
        expect(forced.nextRetryAt == at(3), "a restart that failed to start re-arms its own backoff")
        var terminal = SystemAudioWatchdog()
        terminal.markLost()
        expect(terminal.state == .lost, "markLost is an immediate terminal failure")
    }

    private static func testWatchdogRecovery() {
        var watchdog = SystemAudioWatchdog()
        _ = watchdog.recordFrame(at: t0)
        _ = watchdog.poll(at: at(5))
        _ = watchdog.poll(at: at(6))
        expect(watchdog.state == .restarting(attempt: 2), "setup: second restart in flight")
        expect(watchdog.recordFrame(at: at(7)) == .reconnected(attemptsUsed: 2),
               "frames resuming mid-restart prove recovery with attempts used")
        expect(watchdog.statusMessage == "Computer audio reconnected", "recovery surfaces the reconnected status")
        expect(watchdog.recordFrame(at: at(7.5)) == .healthy, "the next frame settles reconnected back to healthy")
        expect(watchdog.poll(at: at(13)) == .restart(attempt: 1),
               "recovery reset the attempt budget for the next stall")
    }

    // MARK: - V-24 MeetingEndWatch: hold, call switch, end reason

    private static func zoomWatch() -> MeetingEndWatch {
        MeetingEndWatch(holdThreshold: 3, confirmed: true, boundCallID: "native:Zoom")
    }

    private static func testEndHold() {
        var watch = MeetingEndWatch(
            holdThreshold: MeetingEndWatch.defaultHoldThreshold, confirmed: true, boundCallID: "native:Zoom")
        expect(MeetingEndWatch.defaultHoldThreshold == 3, "held end confirmation defaults to 3 absent polls")
        expect(watch.observe(presence: .absent) == .holding(absentPolls: 1, needed: 3) && watch.isHoldingEnd,
               "first absent poll holds the end instead of firing it")
        expect(watch.observe(presence: .absent) == .holding(absentPolls: 2, needed: 3), "second absent poll still holds")
        expect(watch.observe(presence: .absent) == .ended && !watch.isHoldingEnd,
               "third consecutive absent poll confirms the end")

        var returning = zoomWatch()
        _ = returning.observe(presence: .absent)
        _ = returning.observe(presence: .absent)
        expect(returning.observe(presence: .present(callID: "native:Zoom")) == .holdCancelled
                   && !returning.isHoldingEnd && returning.absentPollCount == 0,
               "the bound call returning cancels the hold")
        expect(returning.observe(presence: .absent) == .holding(absentPolls: 1, needed: 3),
               "after cancellation the absence streak restarts from zero")

        var manual = MeetingEndWatch(holdThreshold: 3)
        expect((0..<3).allSatisfy { _ in manual.observe(presence: .absent) == .none },
               "no confirmed call (a manual recording): absence can never end the meeting")

        var legacy = MeetingEndWatch(threshold: 2)
        _ = legacy.observe(present: true)
        expect(legacy.observe(present: false) == .none && legacy.observe(present: false) == .ended,
               "legacy threshold-2 observe(present:) still fires on poll 2")
    }

    private static func testEndHoldCallSwitch() {
        var watch = zoomWatch()
        _ = watch.observe(presence: .absent)
        _ = watch.observe(presence: .absent)
        expect(watch.observe(presence: .differentCall(callID: "native:Teams")) == .callSwitched
                   && !watch.isHoldingEnd && watch.boundCallID == "native:Teams",
               "a different call while holding cancels the hold and rebinds")
        expect(watch.observe(presence: .absent) == .holding(absentPolls: 1, needed: 3)
                   && watch.observe(presence: .absent) == .holding(absentPolls: 2, needed: 3)
                   && watch.observe(presence: .absent) == .ended,
               "the rebound call ends only after its own 3 absent polls")

        var viaPresent = zoomWatch()
        _ = viaPresent.observe(presence: .absent)
        expect(viaPresent.observe(presence: .present(callID: "browser:com.google.Chrome")) == .callSwitched,
               "present-with-different-id is reported as a call switch")
        expect(MeetingWatchScope.native("Zoom").callKey == "native:Zoom"
                   && MeetingWatchScope.browser("com.google.Chrome").callKey == "browser:com.google.Chrome"
                   && MeetingWatchScope.unknown.callKey == nil,
               "call keys distinguish transports; unknown has no identity")
    }

    private static func testUserStopBypassesHold() {
        var watch = zoomWatch()
        _ = watch.observe(presence: .absent)
        expect(watch.isHoldingEnd, "setup: an end hold is pending")
        expect(watch.confirmUserStop() == .user && !watch.isHoldingEnd && !watch.confirmed,
               "user stop wins immediately without waiting out the hold")
        expect(watch.observe(presence: .absent) == .none, "a watch settled by user stop cannot fire afterwards")
    }

    private static func testEndReasonPersistence() {
        for reason in [MeetingEndReason.user, .mic, .calendar, .durationCap, .appTermination, .error] {
            expect(MeetingEndReason(rawValue: reason.rawValue) == reason,
                   "end reason \(reason.rawValue) round-trips its raw value")
        }
        let dir = Selftest.scratchDirectory("reliability")
        let dbURL = dir.appendingPathComponent("meetings.sqlite3")
        let files = dir.appendingPathComponent("files", isDirectory: true)
        let id = UUID().uuidString
        do {
            let store = MeetingStore(url: dbURL, filesRoot: files)
            store.insertProcessing(MeetingRecord(
                id: id, title: "Reliability", startedAt: t0, endedAt: at(600),
                status: .processing, micPath: "\(id)/me.caf", endReason: .mic))
            expect(store.record(id: id)?.endReason == .mic, "insertProcessing persists the end reason")
            expect(store.setEndReason(meetingID: id, reason: .durationCap)
                       && store.record(id: id)?.endReason == .durationCap,
                   "setEndReason updates the stored reason in place")
        }
        // Reopening reruns the idempotent ADD COLUMN migration.
        let reopened = MeetingStore(url: dbURL, filesRoot: files)
        expect(reopened.record(id: id)?.endReason == .durationCap,
               "end reason survives a store reopen (migration is idempotent)")
        expect(reopened.record(id: id)?.title == "Reliability", "reopened store still reads the migrated row")
    }

    // MARK: - V-25 MeetingResumeSidecar

    private static func sampleSidecar(
        meetingID: String = "11111111-1111-1111-1111-111111111111",
        frames: Int64 = 480_000, seconds: Double = 10
    ) -> MeetingResumeSidecar {
        MeetingResumeSidecar(
            meetingID: meetingID, title: "Crash Test", startedAt: t0, updatedAt: at(10),
            micTrack: "me.caf", systemTrack: "them.caf",
            micDurationS: seconds, systemDurationS: seconds, micFrames: frames, systemFrames: frames,
            segmentCount: 1, endReason: nil)
    }

    private static func testSidecarAtomicRoundTrip() {
        let meetingDir = Selftest.scratchDirectory("reliability").appendingPathComponent("m1", isDirectory: true)
        let sidecar = sampleSidecar()
        do {
            try MeetingResumeSidecarStore.write(sidecar, to: meetingDir)
        } catch {
            expect(false, "sidecar write threw: \(error.localizedDescription)")
            return
        }
        let url = MeetingResumeSidecarStore.url(in: meetingDir)
        expect(url.lastPathComponent == "resume.json" && FileManager.default.fileExists(atPath: url.path),
               "sidecar lands at <meeting-dir>/resume.json")
        let permissions = (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
            as? NSNumber)?.intValue
        expect(permissions.map { $0 & 0o777 } == 0o600, "sidecar is owner-only (0600)")
        expect((try? FileManager.default.contentsOfDirectory(atPath: meetingDir.path)) == ["resume.json"],
               "atomic write leaves no temp residue behind")
        let read = MeetingResumeSidecarStore.read(from: meetingDir)
        expect(read == sidecar, "sidecar round-trips every field through JSON")
        expect(read?.schemaVersion == MeetingResumeSidecar.currentSchemaVersion
                   && read?.repairedTotalDurationS == 10 && read?.repairedEndedAt == at(10),
               "repaired duration/ended-at derive from the longer track")

        var updated = sidecar
        updated.micFrames = 960_000
        updated.micDurationS = 20
        updated.updatedAt = at(20)
        try? MeetingResumeSidecarStore.write(updated, to: meetingDir)
        expect(MeetingResumeSidecarStore.read(from: meetingDir)?.micFrames == 960_000,
               "a later checkpoint replaces the earlier one")
        MeetingResumeSidecarStore.remove(from: meetingDir)
        MeetingResumeSidecarStore.remove(from: meetingDir)
        expect(MeetingResumeSidecarStore.read(from: meetingDir) == nil && !FileManager.default.fileExists(atPath: url.path),
               "normal finish removes the crash marker (twice is fine)")
    }

    private static func testSidecarPendingDiscovery() {
        let dir = Selftest.scratchDirectory("reliability")
        try? MeetingResumeSidecarStore.write(
            sampleSidecar(meetingID: "a"), to: dir.appendingPathComponent("a-meeting", isDirectory: true))
        var later = sampleSidecar(meetingID: "b")
        later.startedAt = at(3600)
        later.updatedAt = at(3610)
        try? MeetingResumeSidecarStore.write(later, to: dir.appendingPathComponent("b-meeting", isDirectory: true))
        let corrupt = dir.appendingPathComponent("c-meeting", isDirectory: true)
        try? FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        try? Data("not json".utf8).write(to: MeetingResumeSidecarStore.url(in: corrupt))
        try? Data("plain file".utf8).write(to: dir.appendingPathComponent("meetings.sqlite3"))
        expect(MeetingResumeSidecarStore.pendingSidecars(in: dir).map(\.meetingID) == ["a", "b"],
               "pending discovery finds interrupted meetings in start order, skipping corrupt sidecars and plain files")
        expect(MeetingResumeSidecarStore.pendingSidecars(in: dir.appendingPathComponent("missing")).isEmpty,
               "a missing meetings directory has nothing pending")
    }

    private static func testSidecarReconcileIdempotent() {
        let firstHalf = sampleSidecar(frames: 1_440_000, seconds: 30)
        // The resumed take is a fresh capture of the same meeting whose own
        // totals describe only the second half, checkpointed later.
        var secondHalf = firstHalf
        secondHalf.updatedAt = at(120)
        secondHalf.systemFrames = 1_200_000
        secondHalf.systemDurationS = 25

        let merged = firstHalf.appendingTakeSegment(secondHalf)
        expect(merged.micDurationS == 60 && merged.systemDurationS == 55 && merged.micFrames == 2_880_000
                   && merged.segmentCount == 2 && merged.repairedTotalDurationS == 60
                   && merged.repairedEndedAt == at(60),
               "resuming appends a take: durations and frames add across halves")
        let reconciled = MeetingResumeSidecar.reconcileResume(existing: nil, recovered: firstHalf)
        expect(reconciled == firstHalf, "first recovery adopts the crashed checkpoint as-is")
        let again = MeetingResumeSidecar.reconcileResume(existing: reconciled, recovered: firstHalf)
        expect(again == reconciled && again.segmentCount == 1,
               "recovering the same crash twice changes nothing (no double-merge)")
        expect(MeetingResumeSidecar.reconcileResume(existing: merged, recovered: secondHalf) == merged,
               "a take already merged (frames covered) is not merged again")
        var otherMeeting = secondHalf
        otherMeeting.meetingID = "22222222-2222-2222-2222-222222222222"
        expect(MeetingResumeSidecar.reconcileResume(existing: firstHalf, recovered: otherMeeting) == firstHalf,
               "reconciliation never merges across different meetings")

        var corrupt = firstHalf
        corrupt.micDurationS = -5
        corrupt.systemFrames = -1
        corrupt.segmentCount = 0
        corrupt.updatedAt = at(-60)
        let repaired = corrupt.repaired()
        expect(repaired.micDurationS == 0 && repaired.systemFrames == 0 && repaired.segmentCount == 1
                   && repaired.updatedAt == repaired.startedAt && repaired.repairedTotalDurationS == 30,
               "repair clamps corrupt values without inventing audio")
    }

    private static func testMergeAudioSegments() {
        let dir = Selftest.scratchDirectory("reliability")
        let first = dir.appendingPathComponent("them.caf")
        let second = dir.appendingPathComponent("them.seg1.caf")
        writeCAF(first, frames: 4_800)
        writeCAF(second, frames: 2_400)
        let merged = MeetingAudioCapture.mergeAudioSegments([first, second], into: first)
        expect(merged && (try? AVAudioFile(forReading: first))?.length == 7_200,
               "watchdog take segments merge into one continuous track")
    }

    private static func writeCAF(_ url: URL, frames: Int) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let file = try? AVAudioFile(
                forWriting: url, settings: format.settings,
                commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        for index in 0..<frames { buffer.floatChannelData?[0][index] = 0.25 }
        try? file.write(from: buffer)
    }

    // MARK: - Waveform, Bluetooth, post-call pages

    private static func testAdaptiveWaveformAndDualMeetingBars() {
        let store = WaveformLevelStore()
        for _ in 0..<10 {
            store.push([Float](repeating: 0.14, count: WaveformLevelStore.halfCount))
        }
        let heights = store.displayHeights(settle: false, time: 10.0)
        expect(heights.count == WaveformLevelStore.halfCount && heights[0] > 8,
               "adaptive waveform normalizer lifts quiet speech smoothly")
        store.pushMeetingLevel(mic: 0.6, system: 0.05)
        let dual = store.displayMeetingBars(time: 10.1, maxHeight: 18)
        expect(dual.mic.count == WaveformLevelStore.meetingBarCount
                   && dual.system.count == WaveformLevelStore.meetingBarCount
                   && (dual.mic.max() ?? 0) > (dual.system.max() ?? 0),
               "dual-channel meeting waveform tracks mic and system energy separately")
    }

    private static func testBluetoothStereoHFPHelpers() {
        let airpods = MicrophoneDevice(uid: "ap-1", name: "Sushil's AirPods Pro", isBuiltIn: false, isBluetooth: true)
        let builtIn = MicrophoneDevice(uid: "mac-1", name: "MacBook Pro Microphone", isBuiltIn: true, isBluetooth: false)
        expect(BluetoothBadgeLabel.label(for: airpods, stereoHFPActive: true) == "AirPods HD",
               "AirPods with Stereo HFP active shows AirPods HD badge")
        expect(BluetoothBadgeLabel.label(for: airpods, stereoHFPActive: false) == "AirPods",
               "AirPods without Stereo HFP shows AirPods badge")
        expect(BluetoothBadgeLabel.label(for: builtIn, stereoHFPActive: true) == nil,
               "built-in mic never shows Bluetooth badge")
        let rampDown = StereoHFPVolumeRamp.steps(from: 0.8, to: 0.0, count: 5)
        expect(rampDown.count == 5 && rampDown.first! < 0.8 && rampDown.last! == 0.0,
               "Stereo HFP volume ramp eases smoothly down to zero")
    }

    private static func testPostCallPageFilteringAndPromotion() {
        let left = "you left the meeting - google meet"
        expect(MeetingDetector.titleIndicatesPostCallPage(left), "post-call Meet tab is detected as left")
        expect(!MeetingDetector.titleIndicatesBrowserMeeting(left),
               "post-call Meet tab no longer counts as an active browser meeting")
        expect(MeetingDetector.titleIndicatesBrowserMeeting("meet – abc-defg-hij"),
               "live Meet tab still counts as an active browser meeting")

        let dir = Selftest.scratchDirectory("reliability")
        let store = MeetingStore(url: dir.appendingPathComponent("meetings.sqlite"), filesRoot: dir)
        let id = UUID().uuidString
        let now = Date()
        store.insertProcessing(MeetingRecord(
            id: id, title: "Design Sync", startedAt: now.addingTimeInterval(-60), endedAt: now,
            sourceApp: "Google Meet", calendarEventID: nil,
            status: .processing, micPath: "\(id)/me.caf", systemPath: "\(id)/them.caf"))
        let passages = [
            MeetingLivePassage(key: "me:0", speaker: "me", startMs: 0, endMs: 5_000, text: "Let's ship the new HUD."),
            MeetingLivePassage(
                key: "them:0", speaker: "them", startMs: 5_200, endMs: 10_000,
                text: "Sounds great, let's release today."),
        ]
        MeetingCoordinator.commitPromotedPassages(passages, meetingID: id, in: store)
        store.markProcessing(meetingID: id, notesPending: true)
        expect(store.record(id: id)?.segments.count == 2 && store.canRetryNotes(meetingID: id),
               "promoted live passages commit cleanly and enable instant notes-only stage")
    }
}
#endif
