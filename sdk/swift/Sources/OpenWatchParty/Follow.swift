import Foundation

/// The room position at relay time `t` (SPEC.md §12.2): in `playing`, `min(durationMs, floor(positionMs + max(0, t −
/// atMs) × rate))` in doubles, one rounding per operation; else `positionMs`.
func roomPosition(phase: Phase, positionMs: Int64, atMs: Int64, rate: Double, durationMs: Int64, t: Int64) -> Int64 {
    guard phase == .playing else { return positionMs }
    let elapsed = Double(max(0, t - atMs))
    let moved = elapsed * rate
    let sum = Double(positionMs) + moved
    return min(Int64(sum.rounded(.down)), durationMs)
}

/// Whether the room's position moves at relay time `t`.
func roomRunning(phase: Phase, atMs: Int64, t: Int64) -> Bool { phase == .playing && t >= atMs }

extension Room {
    func position(durationMs: Int64, at t: Int64) -> Int64 {
        roomPosition(phase: phase, positionMs: positionMs, atMs: atMs, rate: rate, durationMs: durationMs, t: t)
    }
}

/// Relay time when local playback of a `playing` room starts (SDK.md §11.2): later than `atMs` when the local file
/// starts after the room's position, `anchor` < 0.
func localStartAt(atMs: Int64, anchor: Int64, rate: Double) -> Double {
    if anchor >= 0 { return Double(atMs) }
    let lead = Double(-anchor) / rate
    return Double(atMs) + lead
}

/// What one reconciliation step reads (SDK.md §11.1).
struct StepInput {
    var phase: Phase
    var positionMs: Int64
    var atMs: Int64
    var rate: Double
    var durationMs: Int64
    var nowMs: Int64
    var offsetMs: Int64
    var playerPositionMs: Int64
    var paused: Bool
    var buffering: Bool
    var playerDurationMs: Int64?
    var canSetRate: Bool
    /// The adapter's seek accuracy, already at least 0.
    var seekAccuracyMs: Int64
    /// The applied rate: the last one the SDK set on the adapter successfully, or nil when unknown (SDK.md §10.2).
    var appliedRate: Double?
    var nudging: Bool
    /// Nil when the SDK never seeked on this adapter.
    var sinceSeekMs: Int64?
    /// How long the last SDK seek on this adapter took (SDK.md §11.1); nil when none finished.
    var seekTookMs: Int64?
    /// How long the last SDK play on this adapter took (SDK.md §11.1); nil when none finished.
    var playTookMs: Int64?
    /// The catch-up state the previous step returned.
    var catchingUp: Bool
    var catchUps: Int64
}

enum StepAction: Equatable {
    case pause
    case setRate(Double)
    case seek(Int64)
    case play
}

struct StepOutput {
    /// In the order pause, setRate, seek, play.
    var actions: [StepAction]
    var nudging: Bool
    /// The play timer: run a step again in this many ms.
    var playInMs: Int64?
    /// A catch-up is under way: its seek is issued, or the player waits ahead for the room.
    var catchingUp = false
    /// The catch-up seeks in a row that haven't brought the player within the seek threshold.
    var catchUps: Int64 = 0
}

/// One reconciliation step (SDK.md §11.2).
func reconcile(_ input: StepInput) -> StepOutput {
    var actions: [StepAction] = []
    if input.phase == .idle { return StepOutput(actions: actions, nudging: false, playInMs: nil) }
    let took = input.seekTookMs ?? 0
    let play = input.playTookMs ?? 0
    // The catch-up lands where the room will be once the seek has landed and the player has started, plus a margin.
    let lead = took + play + min(Owp.seekMarginMaxMs, max(Owp.seekMarginMs, (took + play) / 4))
    let cooled = input.sinceSeekMs.map { $0 >= seekCooldown(catchUps: input.catchUps, took: took) } ?? true
    let end = input.playerDurationMs.flatMap { $0 > 0 ? max(0, $0 - Owp.endMarginMs) : nil }
    func clamp(_ x: Int64) -> Int64 {
        let low = max(0, x)
        return end.map { min(low, $0) } ?? low
    }
    func setRate(_ rate: Double) {
        // An unknown applied rate is always set.
        if input.canSetRate, input.appliedRate.map({ abs($0 - rate) > Owp.rateEpsilon }) ?? true {
            actions.append(.setRate(round6(rate)))
        }
    }

    let anchor = input.positionMs + input.offsetMs
    var held = input.phase != .playing
    var playIn: Int64?
    if input.phase == .playing {
        let startAt = localStartAt(atMs: input.atMs, anchor: anchor, rate: input.rate)
        if Double(input.nowMs) < startAt {
            held = true
            playIn = Int64((startAt - Double(input.nowMs)).rounded(.up))
        }
    }

    if held {
        let holdAt = clamp(anchor)
        if !input.paused { actions.append(.pause) }
        setRate(input.rate)
        if abs(input.playerPositionMs - holdAt) > max(Owp.heldSeekMs, input.seekAccuracyMs) && cooled {
            actions.append(.seek(holdAt))
        }
        return StepOutput(actions: actions, nudging: false, playInMs: playIn)
    }

    let room = roomPosition(
        phase: input.phase, positionMs: input.positionMs, atMs: input.atMs, rate: input.rate,
        durationMs: input.durationMs, t: input.nowMs
    )
    let target = max(0, room + input.offsetMs)
    var nudging = input.nudging && input.canSetRate
    // Both within the end margin: no seek, and a paused player stays paused only at its file's actual end.
    if let end, let duration = input.playerDurationMs, target >= end && input.playerPositionMs >= end {
        setRate(input.rate)
        if input.paused && input.playerPositionMs < duration { actions.append(.play) }
        return StepOutput(actions: actions, nudging: false, playInMs: nil)
    }
    let drift = input.playerPositionMs - target
    // A catch-up seek landed ahead: the paused player waits for the room to reach it, less the time the player takes to
    // start, and then plays.
    if input.catchingUp && input.paused && drift > 0 && input.playerPositionMs <= input.durationMs + input.offsetMs {
        let wait = Int64((Double(drift) / input.rate).rounded(.up)) - play
        if wait <= Owp.catchUpWaitMaxMs {
            setRate(input.rate)
            if wait > 0 {
                return StepOutput(
                    actions: actions, nudging: false, playInMs: wait, catchingUp: true, catchUps: input.catchUps
                )
            }
            actions.append(.play)
            return StepOutput(actions: actions, nudging: false, playInMs: nil, catchUps: input.catchUps)
        }
    }
    if input.buffering {
        return StepOutput(actions: actions, nudging: nudging, playInMs: nil, catchUps: input.catchUps)
    }

    let size = abs(drift)
    let far = size > catchUpThreshold(canSetRate: input.canSetRate, seekAccuracyMs: input.seekAccuracyMs)
    if input.canSetRate {
        if far {
            nudging = false
        } else if nudging {
            nudging = size >= Owp.nudgeExitMs
        } else if size > Owp.deadbandMs {
            nudging = true
        }
    }
    if far && cooled {
        // A catch-up: seek to where the room will be once the seek has landed, as long as the last seek took, and wait
        // there paused. At the end margin there is nothing to wait for: play from there.
        let roomThen = roomPosition(
            phase: input.phase, positionMs: input.positionMs, atMs: input.atMs, rate: input.rate,
            durationMs: input.durationMs, t: input.nowMs + lead
        )
        let landing = clamp(roomThen + input.offsetMs)
        let atEnd = landing == end
        if !input.paused && !atEnd { actions.append(.pause) }
        setRate(input.rate)
        actions.append(.seek(landing))
        if input.paused && atEnd { actions.append(.play) }
        return StepOutput(
            actions: actions, nudging: false, playInMs: nil, catchingUp: !atEnd, catchUps: input.catchUps + 1
        )
    }
    let want: Double
    if nudging {
        let factor = drift > 0 ? 1 - Owp.nudgeFactor : 1 + Owp.nudgeFactor
        want = input.rate * factor
    } else {
        want = input.rate
    }
    setRate(want)
    if input.paused { actions.append(.play) }
    // A catch-up has brought the player back only once it runs within the threshold.
    return StepOutput(
        actions: actions, nudging: nudging, playInMs: nil, catchUps: far || input.paused ? input.catchUps : 0
    )
}

/// Whether a player that follows the running room is too far from it to follow without a seek: past the step's seek
/// threshold, and not with the room within its file's end margin (SDK.md §10.2 rule 10, §11.2).
func farFromRoom(
    room: Room, durationMs: Int64, nowMs: Int64, offsetMs: Int64,
    playerPositionMs: Int64, playerDurationMs: Int64?, canSetRate: Bool, seekAccuracyMs: Int64
) -> Bool {
    let end = playerDurationMs.flatMap { $0 > 0 ? max(0, $0 - Owp.endMarginMs) : nil }
    let target = max(0, room.position(durationMs: durationMs, at: nowMs) + offsetMs)
    if let end, target >= end && playerPositionMs >= end { return false }
    return abs(playerPositionMs - target) > catchUpThreshold(canSetRate: canSetRate, seekAccuracyMs: seekAccuracyMs)
}

/// The drift past which a running player is caught up with a seek rather than nudged or left alone (SDK.md §11.2).
private func catchUpThreshold(canSetRate: Bool, seekAccuracyMs: Int64) -> Int64 {
    max(canSetRate ? Owp.seekMs : Owp.seekOnlyMs, seekAccuracyMs)
}

/// The seek cooldown (SDK.md §11.2): 2000 ms from the last seek's start, or after `Owp.catchUpRetries` catch-ups in a
/// row, a backoff from its end that doubles with each further catch-up.
private func seekCooldown(catchUps: Int64, took: Int64) -> Int64 {
    if catchUps < Owp.catchUpRetries { return Owp.seekCooldownMs }
    var backoff = Owp.catchUpBackoffMs
    var i = Owp.catchUpRetries
    while i < catchUps && backoff < Owp.catchUpBackoffMaxMs {
        backoff *= 2
        i += 1
    }
    return took + min(backoff, Owp.catchUpBackoffMaxMs)
}

/// Rates as sent to the adapter: rounded to 6 decimals, halves away from zero, so 1.25 × 0.96 is 1.2.
func round6(_ x: Double) -> Double {
    let y = x * 1e6
    let t = y.rounded(.towardZero)
    let r = abs(y - t) >= 0.5 ? t + (y < 0 ? -1 : 1) : t
    return r / 1e6
}
