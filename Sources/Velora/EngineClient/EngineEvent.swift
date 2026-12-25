import Foundation

struct ReprocessJobLease: Equatable {
    let requestID: String
    let audio: String

    static func parse(_ object: Any?) -> [Self]? {
        guard let values = object as? [[String: Any]], values.count <= 10_000 else { return nil }
        var leases: [Self] = []
        for value in values {
            guard let id = value["request_id"] as? String, UUID(uuidString: id) != nil,
                  let audio = value["audio"] as? String, !audio.isEmpty, audio.utf8.count <= 4_096 else { return nil }
            leases.append(Self(requestID: id, audio: audio))
        }
        return leases
    }
}

/// Events emitted by velora-engine over the control channel.
/// See docs/ARCHITECTURE.md "Wire protocol".
enum EngineEvent {
    private static let defaultStallAfterS: Double = 20
    /// Engine finished STT startup and is ready for `start`. `setupComplete`
    /// snapshots whether the later writing-model setup has also finished.
    case ready(setupComplete: Bool, sttModel: String?, reprocessJobs: [ReprocessJobLease]? = nil)

    /// Legacy setup completion; does not independently prove speech readiness.
    case setupComplete

    /// The idle miner promoted confirmed vocabulary. Carries a count only;
    /// Swift reads the allow-listed terms from the local projection file.
    case vocabularyPromoted(count: Int)

    /// Display-only streaming transcript used by the fixed live HUD.
    case sessionRoute(session: String, model: String, language: String, fallback: String?)
    case partial(session: String, text: String, confirmed: String, tentative: String)

    /// Raw transcript available (before LLM cleanup).
    case transcript(session: String, raw: String, ms: Int)

    /// A finalization step begins or finishes; its bound applies to the next step.
    case finalizeStarted(session: String, stallAfterS: Double)
    case finalizeProgress(
        session: String, stage: String, completed: Int, total: Int,
        stallAfterS: Double)

    /// The engine reached its configured capture limit and has begun
    /// finalizing. Sent before STT/cleanup so the app can stop the microphone
    /// and freeze the timer immediately.
    case recordingAutoStopped(session: String, durationS: Double, limitS: Double)

    /// Final text to insert. `cleanupApplied == false` means `text` carries the
    /// raw transcript (cleanup skipped, failed, or over budget). `audio` is the
    /// basename of the archived clip under `~/.velora/audio/`, when archiving
    /// is on.
    case final(
        session: String, text: String, raw: String, mode: String?,
        cleanupMs: Int?, cleanupWallMs: Int?, cleanupApplied: Bool,
        totalMs: Int?, audio: String?, autoStopped: Bool,
        failedWindowCount: Int, failedWindowS: Double,
        /// Context kinds the mode put in front of the writing model:
        /// "app", "selection", "clipboard". Empty when no model ran.
        contextUsed: [String] = [])

    /// Graceful-termination acknowledgement after the engine sealed the
    /// active spool. This never carries text and is never inserted.
    case interrupted(session: String, durationS: Double)

    /// A prior process ended mid-dictation. The archived audio is reprocessed
    /// into History only; it never enters the live final/insertion path.
    case interruptedDictation(session: String, audio: String, durationS: Double)
    case interruptedAck(session: String)
    case cancelled(session: String)

    /// Result of a History `reprocess` command: a re-run of an archived clip
    /// through a (possibly different) STT model / mode. Routed to the History
    /// UI, not the live dictation flow.
    case reprocessed(
        id: Int64?, audio: String, raw: String, text: String, mode: String?,
        sttModel: String?, sttMs: Int, cleanupMs: Int, cleanupApplied: Bool,
        cleanupWallMs: Int?)
    case reprocessFailed(id: Int64?, error: String, code: String)
    case reprocessActivity(requestID: String, audio: String?, active: Bool)

    /// Text-only formatting is preview-only: it never enters live insertion.
    case textFormatted(requestID: String, result: TextFormattingResult)
    case textFormatFailed(requestID: String, error: String, code: String)

    /// Safe Voice Edit result: the transformed selection (or the original
    /// text when `applied` is false — a guard tripped or the model declined).
    case edited(id: String?, text: String, applied: Bool, ms: Int, reason: String?)
    case editFailed(id: String?, error: String, code: String)

    /// Action Mode: one planned step, the moment the model finished writing
    /// it. Raw JSON, so `ActionStep.decode` is the only thing that gives it
    /// meaning.
    case actionStep(id: String?, turn: Int, step: Any)
    /// Action Mode: the plan for this turn is complete.
    case actionTurn(id: String?, report: ActionTurnReport)
    /// `turn` is nil when no turn was opened.
    case actionFailed(id: String?, turn: Int?, error: String, code: String)

    /// File-transcription command reached the engine (sent before decoding —
    /// distinguishes "working" from "command dropped while disconnected").
    case transcribeAccepted(id: String?)

    /// File-transcription job accepted: decoded duration and chunk count.
    case transcribeStarted(id: String?, durationS: Double, chunks: Int)

    /// File-transcription progress, 0…1.
    case transcribeProgress(id: String?, fraction: Double)

    /// File-transcription result.
    case transcribed(
        id: String?, path: String, text: String, mode: String?,
        durationS: Double, sttMs: Int)

    /// File-transcription failed (includes user-initiated cancel).
    case transcribeFailed(id: String?, error: String)

    case meetingTranscribeAccepted(id: String?, meetingID: String, speaker: MeetingSpeaker)
    case meetingTranscribeStarted(
        id: String?, meetingID: String, speaker: MeetingSpeaker,
        durationS: Double, chunks: Int, startChunk: Int, restarted: Bool)
    case meetingSegment(id: String?, segment: MeetingSegment)
    case meetingTranscribeProgress(
        id: String?, meetingID: String, speaker: MeetingSpeaker, fraction: Double)
    /// `silent`: the track held only digital silence (the device delivered
    /// zeros), so it contributes no lines by design rather than by failure.
    case meetingTranscribed(
        id: String?, meetingID: String, speaker: MeetingSpeaker,
        durationS: Double, chunks: Int, silent: Bool = false)
    case meetingTranscribeFailed(
        id: String?, meetingID: String, speaker: MeetingSpeaker?,
        error: String, code: String?)
    case meetingSubtitlesProgress(id: String, meetingID: String, fraction: Double)
    case meetingSubtitlesReady(id: String, result: MeetingSubtitleResult)
    case meetingSubtitlesFailed(id: String, meetingID: String, error: String, code: String)
    case meetingNotesAccepted(id: String?, meetingID: String)
    case meetingNotesProgress(id: String?, meetingID: String, fraction: Double)
    case meetingNotesReady(id: String?, meetingID: String, notes: MeetingNotes)
    case meetingNotesFailed(id: String?, meetingID: String, error: String, code: String?)

    /// Engine-reported error, optionally scoped to a session.
    case error(session: String?, message: String)
    case recoveryBusy(session: String, id: Int64?)

    /// Response to `ping`.
    case downloadStatus(DownloadSnapshot)
    case modelSet(model: String, kind: DownloadKind, requestID: String?)
    case selectionRejected(model: String, kind: DownloadKind, requestID: String, message: String)
    case editPhase(id: String?, phase: EditPhase, stallAfterS: Double)
    case pong

    /// Response to `status`.
    case status([String: Any])

    /// Response to key-down `warm` (V-02).
    case warmed(started: Bool, reason: String)

    /// The answer to a one-shot question sent through `EngineQuery`:
    /// `dictionary_tested`, `cleanup_backends`, `cleanup_benchmark`.
    case reply(name: String, id: String, payload: [String: Any])

    /// Anything this client version doesn't know; ignored but logged.
    case unknown([String: Any])

    /// Decodes an event from a JSON control frame payload.
    static func parse(_ object: [String: Any]) -> EngineEvent {
        let name = (object["event"] as? String) ?? (object["reply"] as? String) ?? ""
        switch name {
        case "download_status":
            guard let snapshot = DownloadSnapshot.parse(object) else { return .unknown(object) }
            return .downloadStatus(snapshot)
        case "model_set":
            guard let model = object["model"] as? String, !model.isEmpty,
                  let kind = (object["kind"] as? String).flatMap(DownloadKind.init(rawValue:))
            else { return .unknown(object) }
            return .modelSet(model: model, kind: kind, requestID: object["request_id"] as? String)
        case "edit_phase":
            guard let phase = (object["phase"] as? String).flatMap(EditPhase.init(rawValue:)),
                  let budget = (object["stall_after_s"] as? NSNumber)?.doubleValue,
                  budget.isFinite, budget > 0 else { return .unknown(object) }
            return .editPhase(id: object["id"] as? String, phase: phase, stallAfterS: budget)
        case "ready":
            return .ready(
                setupComplete: object["setup_complete"] as? Bool ?? false,
                sttModel: object["stt_model"] as? String,
                reprocessJobs: ReprocessJobLease.parse(object["reprocess_jobs"]))
        case "setup_complete":
            return .setupComplete
        case "vocabulary_promoted":
            return .vocabularyPromoted(
                count: (object["count"] as? NSNumber)?.intValue ?? 0)
        case "session_route":
            return .sessionRoute(session: object["session"] as? String ?? "",
                model: object["model"] as? String ?? "", language: object["language"] as? String ?? "",
                fallback: object["fallback"] as? String)
        case "partial":
            let text = object["text"] as? String ?? ""
            return .partial(
                session: object["session"] as? String ?? "",
                text: text,
                confirmed: object["confirmed"] as? String ?? text,
                tentative: object["tentative"] as? String ?? "")
        case "transcript":
            return .transcript(
                session: object["session"] as? String ?? "",
                raw: object["raw"] as? String ?? "",
                ms: object["ms"] as? Int ?? 0)
        case "finalize_started":
            return .finalizeStarted(
                session: object["session"] as? String ?? "",
                stallAfterS: (object["stall_after_s"] as? NSNumber)?.doubleValue
                    ?? Self.defaultStallAfterS)
        case "finalize_progress":
            return .finalizeProgress(
                session: object["session"] as? String ?? "",
                stage: object["stage"] as? String ?? "",
                completed: (object["completed"] as? NSNumber)?.intValue ?? 0,
                total: (object["total"] as? NSNumber)?.intValue ?? 0,
                stallAfterS: (object["stall_after_s"] as? NSNumber)?.doubleValue
                    ?? Self.defaultStallAfterS)
        case "recording_auto_stopped":
            return .recordingAutoStopped(
                session: object["session"] as? String ?? "",
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0,
                limitS: (object["limit_s"] as? NSNumber)?.doubleValue ?? 0)
        case "final":
            return .final(
                session: object["session"] as? String ?? "",
                text: object["text"] as? String ?? "",
                raw: object["raw"] as? String ?? (object["text"] as? String ?? ""),
                mode: object["mode"] as? String,
                cleanupMs: object["cleanup_ms"] as? Int,
                cleanupWallMs: object["cleanup_wall_ms"] as? Int,
                cleanupApplied: object["cleanup_applied"] as? Bool ?? false,
                totalMs: object["total_ms"] as? Int,
                audio: object["audio"] as? String,
                autoStopped: object["auto_stopped"] as? Bool ?? false,
                failedWindowCount: object["failed_window_count"] as? Int ?? 0,
                failedWindowS: (object["failed_window_s"] as? NSNumber)?.doubleValue ?? 0,
                contextUsed: object["context_used"] as? [String] ?? [])
        case "interrupted":
            return .interrupted(
                session: object["session"] as? String ?? "",
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0)
        case "interrupted_dictation":
            return .interruptedDictation(
                session: object["session"] as? String ?? "",
                audio: object["audio"] as? String ?? "",
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0)
        case "interrupted_ack":
            return .interruptedAck(session: object["session"] as? String ?? "")
        case "cancelled":
            return .cancelled(session: object["session"] as? String ?? "")
        case "reprocessed":
            return .reprocessed(
                id: (object["id"] as? Int).map(Int64.init),
                audio: object["audio"] as? String ?? "",
                raw: object["raw"] as? String ?? "",
                text: object["text"] as? String ?? "",
                mode: object["mode"] as? String,
                sttModel: object["stt_model"] as? String,
                sttMs: object["stt_ms"] as? Int ?? 0,
                cleanupMs: object["cleanup_ms"] as? Int ?? 0,
                cleanupApplied: object["cleanup_applied"] as? Bool ?? false,
                cleanupWallMs: object["cleanup_wall_ms"] as? Int)
        case "reprocess_failed":
            return .reprocessFailed(
                id: (object["id"] as? NSNumber)?.int64Value,
                error: object["error"] as? String ?? "reprocess failed",
                code: object["code"] as? String ?? "failed")
        case "reprocess_activity":
            guard let id = object["request_id"] as? String, UUID(uuidString: id) != nil,
                  let active = object["active"] as? Bool else { return .unknown(object) }
            return .reprocessActivity(requestID: id, audio: object["audio"] as? String, active: active)
        case "text_formatted":
            guard let requestID = object["request_id"] as? String, !requestID.isEmpty,
                  let raw = object["raw"] as? String,
                  let text = object["text"] as? String,
                  let mode = object["mode"] as? String else { return .unknown(object) }
            return .textFormatted(requestID: requestID, result: TextFormattingResult(
                raw: raw, text: text, mode: mode,
                reason: object["reason"] as? String ?? "unknown",
                cleanupApplied: object["cleanup_applied"] as? Bool ?? false,
                cleanupMs: object["cleanup_ms"] as? Int ?? 0))
        case "text_format_failed":
            guard let requestID = object["request_id"] as? String, !requestID.isEmpty
            else { return .unknown(object) }
            return .textFormatFailed(requestID: requestID,
                error: object["error"] as? String ?? "Could not format this text.",
                code: object["code"] as? String ?? "failed")
        case "edited":
            return .edited(
                id: object["id"] as? String,
                text: object["text"] as? String ?? "",
                applied: object["applied"] as? Bool ?? false,
                ms: object["ms"] as? Int ?? 0,
                reason: object["reason"] as? String)
        case "edit_failed":
            return .editFailed(
                id: object["id"] as? String,
                error: object["error"] as? String ?? "edit failed",
                code: object["code"] as? String ?? "failed")
        case "action_step":
            guard let step = object["step"] else { return .unknown(object) }
            return .actionStep(
                id: object["id"] as? String, turn: object["turn"] as? Int ?? 0, step: step)
        case "action_turn":
            return .actionTurn(
                id: object["id"] as? String,
                report: ActionTurnReport(
                    turn: object["turn"] as? Int ?? 0,
                    done: object["done"] as? Bool ?? false,
                    summary: object["summary"] as? String ?? "",
                    stepCount: object["step_count"] as? Int ?? 0,
                    ms: object["ms"] as? Int ?? 0,
                    firstStepMs: object["first_step_ms"] as? Int,
                    brain: object["brain"] as? String ?? "",
                    notice: object["notice"] as? String ?? ""))
        case "action_failed":
            return .actionFailed(
                id: object["id"] as? String,
                turn: object["turn"] as? Int,
                error: object["error"] as? String ?? "action failed",
                code: object["code"] as? String ?? "failed")
        case "transcribe_accepted":
            return .transcribeAccepted(id: object["id"] as? String)
        case "transcribe_started":
            return .transcribeStarted(
                id: object["id"] as? String,
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0,
                chunks: object["chunks"] as? Int ?? 1)
        case "transcribe_progress":
            return .transcribeProgress(
                id: object["id"] as? String,
                fraction: (object["fraction"] as? NSNumber)?.doubleValue ?? 0)
        case "transcribed":
            return .transcribed(
                id: object["id"] as? String,
                path: object["path"] as? String ?? "",
                text: object["text"] as? String ?? "",
                mode: object["mode"] as? String,
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0,
                sttMs: object["stt_ms"] as? Int ?? 0)
        case "transcribe_failed":
            return .transcribeFailed(
                id: object["id"] as? String,
                error: object["error"] as? String ?? "transcription failed")
        case "meeting_transcribe_accepted":
            return .meetingTranscribeAccepted(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                speaker: MeetingSpeaker(rawValue: object["speaker"] as? String ?? "") ?? .them)
        case "meeting_transcribe_started":
            return .meetingTranscribeStarted(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                speaker: MeetingSpeaker(rawValue: object["speaker"] as? String ?? "") ?? .them,
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0,
                chunks: (object["chunks"] as? NSNumber)?.intValue ?? 0,
                startChunk: (object["start_chunk"] as? NSNumber)?.intValue ?? 0,
                restarted: object["restarted"] as? Bool ?? false)
        case "meeting_segment":
            let meetingID = object["meeting_id"] as? String ?? ""
            return .meetingSegment(
                id: object["id"] as? String,
                segment: MeetingSegment(
                    meetingID: meetingID,
                    speaker: MeetingSpeaker(rawValue: object["speaker"] as? String ?? "") ?? .them,
                    chunkIndex: (object["chunk_index"] as? NSNumber)?.intValue ?? 0,
                    startMs: (object["start_ms"] as? NSNumber)?.intValue ?? 0,
                    endMs: (object["end_ms"] as? NSNumber)?.intValue ?? 0,
                    text: object["text"] as? String ?? ""))
        case "meeting_transcribe_progress":
            return .meetingTranscribeProgress(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                speaker: MeetingSpeaker(rawValue: object["speaker"] as? String ?? "") ?? .them,
                fraction: (object["fraction"] as? NSNumber)?.doubleValue ?? 0)
        case "meeting_transcribed":
            return .meetingTranscribed(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                speaker: MeetingSpeaker(rawValue: object["speaker"] as? String ?? "") ?? .them,
                durationS: (object["duration_s"] as? NSNumber)?.doubleValue ?? 0,
                chunks: (object["chunks"] as? NSNumber)?.intValue ?? 0,
                silent: object["silent"] as? Bool ?? false)
        case "meeting_transcribe_failed":
            return .meetingTranscribeFailed(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                speaker: (object["speaker"] as? String).flatMap(MeetingSpeaker.init(rawValue:)),
                error: object["error"] as? String ?? "meeting transcription failed",
                code: object["code"] as? String)
        case "meeting_subtitles_progress":
            guard let id = object["id"] as? String, UUID(uuidString: id) != nil,
                  let meetingID = object["meeting_id"] as? String,
                  let fraction = object["fraction"] as? Double, fraction.isFinite,
                  (0...1).contains(fraction) else { return .unknown(object) }
            return .meetingSubtitlesProgress(id: id, meetingID: meetingID, fraction: fraction)
        case "meeting_subtitles_ready":
            guard let id = object["id"] as? String, UUID(uuidString: id) != nil else { return .unknown(object) }
            guard let result = MeetingSubtitleResult.parse(object) else {
                return .meetingSubtitlesFailed(id: id, meetingID: object["meeting_id"] as? String ?? "",
                    error: "The engine returned invalid subtitle timing. Generate again or use the timed transcript.", code: "invalid_result")
            }
            return .meetingSubtitlesReady(id: id, result: result)
        case "meeting_subtitles_failed":
            guard let id = object["id"] as? String, UUID(uuidString: id) != nil else { return .unknown(object) }
            return .meetingSubtitlesFailed(id: id, meetingID: object["meeting_id"] as? String ?? "",
                error: object["error"] as? String ?? "Subtitle generation failed.",
                code: object["code"] as? String ?? "failed")
        case "meeting_notes_accepted":
            return .meetingNotesAccepted(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "")
        case "meeting_notes_progress":
            return .meetingNotesProgress(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                fraction: (object["fraction"] as? NSNumber)?.doubleValue ?? 0)
        case "meeting_notes_ready":
            return .meetingNotesReady(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                notes: MeetingNotes(
                    summary: object["summary"] as? String ?? "",
                    decisions: object["decisions"] as? [String] ?? [],
                    actionItems: object["action_items"] as? [String] ?? [],
                    partial: object["partial"] as? Bool ?? false,
                    chapters: MeetingChapter.parse(object["chapters"])))
        case "meeting_notes_failed":
            return .meetingNotesFailed(
                id: object["id"] as? String,
                meetingID: object["meeting_id"] as? String ?? "",
                error: object["error"] as? String ?? "meeting note generation failed",
                code: object["code"] as? String)
        case "error":
            if object["command"] as? String == "set_model",
               let model = object["model"] as? String,
               let kind = (object["kind"] as? String).flatMap(DownloadKind.init(rawValue:)),
               let requestID = object["request_id"] as? String {
                return .selectionRejected(model: model, kind: kind, requestID: requestID,
                                          message: object["message"] as? String ?? "Model selection rejected")
            }
            if object["message"] as? String == "busy recovering" {
                return .recoveryBusy(
                    session: object["session"] as? String ?? "",
                    id: (object["recovering_id"] as? NSNumber)?.int64Value)
            }
            return .error(
                session: object["session"] as? String,
                message: object["message"] as? String
                    ?? object["error"] as? String ?? "Engine error")
        case "pong":
            return .pong
        case "warmed":
            return .warmed(
                started: object["started"] as? Bool ?? false,
                reason: object["reason"] as? String ?? "")
        case "status":
            return .status(object)
        case "dictionary_tested", "cleanup_backends", "cleanup_benchmark":
            guard let id = object["id"] as? String else { return .unknown(object) }
            return .reply(name: object["event"] as? String ?? "", id: id, payload: object)
        default:
            return .unknown(object)
        }
    }
}
