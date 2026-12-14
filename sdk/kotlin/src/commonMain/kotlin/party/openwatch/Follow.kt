package party.openwatch

import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.sign
import kotlin.math.truncate

/**
 * The room position at relay time [t] (SPEC.md §12.2): in `playing`, `min(durationMs, floor(positionMs + max(0, t −
 * atMs) × rate))` in doubles, one rounding per operation; else `positionMs`.
 */
internal fun roomPosition(phase: Phase, positionMs: Long, atMs: Long, rate: Double, durationMs: Long, t: Long): Long {
    if (phase != Phase.PLAYING) return positionMs
    val elapsed = maxOf(0L, t - atMs).toDouble()
    val moved = elapsed * rate
    val sum = positionMs.toDouble() + moved
    return minOf(floor(sum).toLong(), durationMs)
}

/** Whether the room's position moves at relay time [t]. */
internal fun roomRunning(phase: Phase, atMs: Long, t: Long): Boolean = phase == Phase.PLAYING && t >= atMs

internal fun Room.positionAt(durationMs: Long, t: Long): Long = roomPosition(phase, positionMs, atMs, rate, durationMs, t)

/**
 * Relay time when local playback of a `playing` room starts (SDK.md §11.2): later than [atMs] when the local file
 * starts after the room's position, [anchor] (the local position at [atMs]) < 0.
 */
internal fun localStartAt(atMs: Long, anchor: Long, rate: Double): Double {
    if (anchor >= 0) return atMs.toDouble()
    val lead = (-anchor).toDouble() / rate
    return atMs.toDouble() + lead
}

/** What one reconciliation step reads (SDK.md §11.1). */
internal class StepInput(
    val phase: Phase,
    val positionMs: Long,
    val atMs: Long,
    val rate: Double,
    val durationMs: Long,
    val nowMs: Long,
    val offsetMs: Long,
    val playerPositionMs: Long,
    val paused: Boolean,
    val buffering: Boolean,
    val playerDurationMs: Long?,
    val canSetRate: Boolean,
    /** The adapter's seek accuracy, already at least 0. */
    val seekAccuracyMs: Long,
    /** The applied rate: the last one the SDK set on the adapter successfully, or null when unknown (SDK.md §10.2). */
    val appliedRate: Double?,
    val nudging: Boolean,
    /** Null when the SDK never seeked on this adapter. */
    val sinceSeekMs: Long?,
    /** How long the last SDK seek on this adapter took (SDK.md §11.1); null when none finished. */
    val seekTookMs: Long?,
    /** How long the last SDK play on this adapter took (SDK.md §11.1); null when none finished. */
    val playTookMs: Long?,
    /** The catch-up state the previous step returned. */
    val catchingUp: Boolean,
    val catchUps: Long,
)

internal sealed interface StepAction {
    data object Pause : StepAction

    data class SetRate(val rate: Double) : StepAction

    data class Seek(val positionMs: Long) : StepAction

    data object Play : StepAction
}

internal class StepOutput(
    /** In the order pause, setRate, seek, play. */
    val actions: List<StepAction>,
    val nudging: Boolean,
    /** The play timer: run a step again in this many ms. */
    val playInMs: Long?,
    /** A catch-up is under way: its seek is issued, or the player waits ahead for the room. */
    val catchingUp: Boolean = false,
    /** The catch-up seeks in a row that haven't brought the player within the seek threshold. */
    val catchUps: Long = 0,
)

/** One reconciliation step (SDK.md §11.2). */
internal fun reconcile(input: StepInput): StepOutput {
    val actions = mutableListOf<StepAction>()
    if (input.phase == Phase.IDLE) return StepOutput(actions, nudging = false, playInMs = null)
    val took = input.seekTookMs ?: 0L
    val play = input.playTookMs ?: 0L
    // The catch-up lands where the room will be once the seek has landed and the player has started, plus a margin.
    val lead = took + play + minOf(Owp.SEEK_MARGIN_MAX_MS, maxOf(Owp.SEEK_MARGIN_MS, (took + play) / 4))
    val cooled = input.sinceSeekMs == null || input.sinceSeekMs >= seekCooldown(input.catchUps, took)
    val end = input.playerDurationMs?.takeIf { it > 0 }?.let { maxOf(0L, it - Owp.END_MARGIN_MS) }
    fun clamp(x: Long): Long = maxOf(0L, x).let { if (end != null) minOf(it, end) else it }
    fun setRate(rate: Double) {
        // An unknown applied rate is always set.
        val applied = input.appliedRate
        if (input.canSetRate && (applied == null || abs(applied - rate) > Owp.RATE_EPSILON)) actions += StepAction.SetRate(round6(rate))
    }

    val anchor = input.positionMs + input.offsetMs
    var held = input.phase != Phase.PLAYING
    var playIn: Long? = null
    if (input.phase == Phase.PLAYING) {
        val startAt = localStartAt(input.atMs, anchor, input.rate)
        if (input.nowMs.toDouble() < startAt) {
            held = true
            playIn = ceil(startAt - input.nowMs.toDouble()).toLong()
        }
    }

    if (held) {
        val holdAt = clamp(anchor)
        if (!input.paused) actions += StepAction.Pause
        setRate(input.rate)
        if (abs(input.playerPositionMs - holdAt) > maxOf(Owp.HELD_SEEK_MS, input.seekAccuracyMs) && cooled) actions += StepAction.Seek(holdAt)
        return StepOutput(actions, nudging = false, playInMs = playIn)
    }

    val room = roomPosition(input.phase, input.positionMs, input.atMs, input.rate, input.durationMs, input.nowMs)
    val target = maxOf(0L, room + input.offsetMs)
    var nudging = input.nudging && input.canSetRate
    // Both within the end margin: no seek, and a paused player stays paused only at its file's actual end.
    if (end != null && target >= end && input.playerPositionMs >= end) {
        setRate(input.rate)
        if (input.paused && input.playerPositionMs < input.playerDurationMs!!) actions += StepAction.Play
        return StepOutput(actions, nudging = false, playInMs = null)
    }
    val drift = input.playerPositionMs - target
    // A catch-up seek landed ahead: the paused player waits for the room to reach it, less the time the player takes to
    // start, and then plays.
    if (input.catchingUp && input.paused && drift > 0 && input.playerPositionMs <= input.durationMs + input.offsetMs) {
        val wait = ceil(drift.toDouble() / input.rate).toLong() - play
        if (wait <= Owp.CATCH_UP_WAIT_MAX_MS) {
            setRate(input.rate)
            if (wait > 0) return StepOutput(actions, nudging = false, playInMs = wait, catchingUp = true, catchUps = input.catchUps)
            actions += StepAction.Play
            return StepOutput(actions, nudging = false, playInMs = null, catchUps = input.catchUps)
        }
    }
    if (input.buffering) return StepOutput(actions, nudging = nudging, playInMs = null, catchUps = input.catchUps)

    val size = abs(drift)
    val far = size > catchUpThreshold(input.canSetRate, input.seekAccuracyMs)
    if (input.canSetRate) {
        when {
            far -> nudging = false
            nudging -> nudging = size >= Owp.NUDGE_EXIT_MS
            size > Owp.DEADBAND_MS -> nudging = true
        }
    }
    if (far && cooled) {
        // A catch-up: seek to where the room will be once the seek has landed, as long as the last seek took, and wait
        // there paused. At the end margin there is nothing to wait for: play from there.
        val roomThen =
            roomPosition(input.phase, input.positionMs, input.atMs, input.rate, input.durationMs, input.nowMs + lead)
        val landing = clamp(roomThen + input.offsetMs)
        val atEnd = landing == end
        if (!input.paused && !atEnd) actions += StepAction.Pause
        setRate(input.rate)
        actions += StepAction.Seek(landing)
        if (input.paused && atEnd) actions += StepAction.Play
        return StepOutput(actions, nudging = false, playInMs = null, catchingUp = !atEnd, catchUps = input.catchUps + 1)
    }
    val want = if (nudging) {
        val factor = if (drift > 0) 1 - Owp.NUDGE_FACTOR else 1 + Owp.NUDGE_FACTOR
        input.rate * factor
    } else {
        input.rate
    }
    setRate(want)
    if (input.paused) actions += StepAction.Play
    // A catch-up has brought the player back only once it runs within the threshold.
    return StepOutput(actions, nudging = nudging, playInMs = null, catchUps = if (far || input.paused) input.catchUps else 0)
}

/**
 * Whether a player that follows the running room is too far from it to follow without a seek: past the step's seek
 * threshold, and not with the room within its file's end margin (SDK.md §10.2 rule 10, §11.2).
 */
internal fun farFromRoom(
    room: Room,
    durationMs: Long,
    nowMs: Long,
    offsetMs: Long,
    playerPositionMs: Long,
    playerDurationMs: Long?,
    canSetRate: Boolean,
    seekAccuracyMs: Long,
): Boolean {
    val end = playerDurationMs?.takeIf { it > 0 }?.let { maxOf(0L, it - Owp.END_MARGIN_MS) }
    val target = maxOf(0L, room.positionAt(durationMs, nowMs) + offsetMs)
    if (end != null && target >= end && playerPositionMs >= end) return false
    return abs(playerPositionMs - target) > catchUpThreshold(canSetRate, seekAccuracyMs)
}

/** The drift past which a running player is caught up with a seek rather than nudged or left alone (SDK.md §11.2). */
private fun catchUpThreshold(canSetRate: Boolean, seekAccuracyMs: Long): Long =
    maxOf(if (canSetRate) Owp.SEEK_MS else Owp.SEEK_ONLY_MS, seekAccuracyMs)

/**
 * The seek cooldown (SDK.md §11.2): 2000 ms from the last seek's start, or after [Owp.CATCH_UP_RETRIES] catch-ups in a
 * row, a backoff from its end that doubles with each further catch-up.
 */
private fun seekCooldown(catchUps: Long, took: Long): Long {
    if (catchUps < Owp.CATCH_UP_RETRIES) return Owp.SEEK_COOLDOWN_MS
    var backoff = Owp.CATCH_UP_BACKOFF_MS
    var i = Owp.CATCH_UP_RETRIES
    while (i < catchUps && backoff < Owp.CATCH_UP_BACKOFF_MAX_MS) {
        backoff *= 2
        i++
    }
    return took + minOf(backoff, Owp.CATCH_UP_BACKOFF_MAX_MS)
}

/** Rates as sent to the adapter: rounded to 6 decimals, halves away from zero, so 1.25 × 0.96 is 1.2. */
private fun round6(x: Double): Double {
    val y = x * 1e6
    val t = truncate(y)
    val r = if (abs(y - t) >= 0.5) t + sign(y) else t
    return r / 1e6
}
