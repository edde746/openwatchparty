import { roomPosition, type Timeline } from "./timeline.ts";

/**
 * What a reconciliation step reads from the player. `rate` is the applied rate, the last one the SDK set on it
 * successfully, or null when it is unknown; `seekAccuracyMs` is the adapter's read, already an integer ≥ 0.
 */
export interface StepPlayer {
  positionMs: number;
  paused: boolean;
  buffering: boolean;
  durationMs: number | null;
  canSetRate: boolean;
  rate: number | null;
  seekAccuracyMs: number;
}

/** One reconciliation step's input (SDK.md §11.1). */
export interface StepInput {
  room: Timeline;
  /** The media's `durationMs`. */
  durationMs: number;
  serverNowMs: number;
  offsetMs: number;
  player: StepPlayer;
  nudging: boolean;
  /** Time since the SDK last issued a seek on this player; null when it never did. */
  sinceSeekMs: number | null;
  /** How long the last SDK seek on this player took; null when none finished (SDK.md §11.1). */
  seekTookMs: number | null;
  /** How long the last SDK play on this player took; null when none finished (SDK.md §11.1). */
  playTookMs: number | null;
  /** The catch-up state the previous step returned. */
  catchingUp: boolean;
  catchUps: number;
}

export type StepAction =
  | { do: "pause" }
  | { do: "setRate"; rate: number }
  | { do: "seek"; positionMs: number }
  | { do: "play" };

export interface StepResult {
  /** In the order pause, setRate, seek, play. */
  actions: StepAction[];
  nudging: boolean;
  /** When set, run a step again after this many ms (the play timer). */
  playInMs: number | null;
  /** A catch-up is under way: its seek is issued, or the player waits ahead for the room. */
  catchingUp: boolean;
  /** The catch-up seeks in a row that haven't brought the player within the seek threshold. */
  catchUps: number;
}

const DEADBAND_MS = 350;
const NUDGE_EXIT_MS = 150;
const SEEK_MS = 2000;
const SEEK_ONLY_MS = 1000;
const NUDGE = 0.04;
const SEEK_MARGIN_MS = 250;
const SEEK_MARGIN_MAX_MS = 5000;
const CATCH_UP_WAIT_MAX_MS = 10000;
const SEEK_COOLDOWN_MS = 2000;
const CATCH_UP_RETRIES = 3;
const CATCH_UP_BACKOFF_MS = 5000;
const CATCH_UP_BACKOFF_MAX_MS = 30000;
const HELD_SEEK_MS = 500;
const END_MARGIN_MS = 1000;
const RATE_EPSILON = 0.001;

/** @internal The seek threshold `ms` for an adapter that declares `seekAccuracyMs` (SDK.md §11.2). */
export function seekThreshold(ms: number, seekAccuracyMs: number): number {
  return Math.max(ms, seekAccuracyMs);
}

/**
 * Whether a player that follows the running room is too far from it to follow without a seek: past the step's seek
 * threshold, and not with the room within its file's end margin (SDK.md §10.2 rule 10, §11.2).
 */
export function farFromRoom(
  room: Timeline,
  durationMs: number,
  serverNowMs: number,
  offsetMs: number,
  player: Pick<StepPlayer, "positionMs" | "durationMs" | "canSetRate" | "seekAccuracyMs">,
): boolean {
  const end = endLimit(player.durationMs);
  const target = Math.max(0, roomPosition(room, durationMs, serverNowMs) + offsetMs);
  if (end !== null && target >= end && player.positionMs >= end) return false;
  return Math.abs(player.positionMs - target) > catchUpThreshold(player);
}

// The drift past which a running player is caught up with a seek rather than nudged or left alone.
function catchUpThreshold(player: Pick<StepPlayer, "canSetRate" | "seekAccuracyMs">): number {
  return seekThreshold(player.canSetRate ? SEEK_MS : SEEK_ONLY_MS, player.seekAccuracyMs);
}

/**
 * Where a held player waits, and when it may start: the step's hold rule (SDK.md §11.2). Null when the player isn't
 * held (it follows the running room).
 */
export function holdPoint(
  room: Timeline,
  offsetMs: number,
  serverNowMs: number,
  playerDurationMs: number | null,
): { holdAtMs: number; playInMs: number | null } | null {
  const anchor = room.positionMs + offsetMs;
  let playInMs: number | null = null;
  if (room.phase === "playing") {
    // The quotient is its own double (SDK.md §2).
    const startAt = room.atMs + (anchor < 0 ? -anchor / room.rate : 0);
    if (serverNowMs >= startAt) return null;
    playInMs = Math.ceil(startAt - serverNowMs);
  }
  return { holdAtMs: clampLocal(anchor, playerDurationMs), playInMs };
}

/**
 * One reconciliation step (SDK.md §11.2). Pure: the caller runs the actions and keeps `nudging` and the catch-up
 * state.
 */
export function reconcile(input: StepInput): StepResult {
  const out: StepResult = { actions: [], nudging: false, playInMs: null, catchingUp: false, catchUps: 0 };
  const { room, player } = input;
  if (room.phase === "idle") return out;
  const rate = room.rate;
  const accuracy = player.seekAccuracyMs;
  const took = input.seekTookMs ?? 0;
  const play = input.playTookMs ?? 0;
  // The catch-up lands where the room will be once the seek has landed and the player has started, plus a margin.
  const lead = took + play + Math.min(SEEK_MARGIN_MAX_MS, Math.max(SEEK_MARGIN_MS, Math.floor((took + play) / 4)));
  const cooled = input.sinceSeekMs === null || input.sinceSeekMs >= cooldown(input.catchUps, took);
  // An unknown applied rate is always set.
  const setRate = (want: number) => {
    if (player.canSetRate && (player.rate === null || Math.abs(player.rate - want) > RATE_EPSILON)) {
      out.actions.push({ do: "setRate", rate: Math.round(want * 1e6) / 1e6 });
    }
  };

  const hold = holdPoint(room, input.offsetMs, input.serverNowMs, player.durationMs);
  if (hold !== null) {
    out.playInMs = hold.playInMs;
    if (!player.paused) out.actions.push({ do: "pause" });
    setRate(rate);
    if (Math.abs(player.positionMs - hold.holdAtMs) > seekThreshold(HELD_SEEK_MS, accuracy) && cooled) {
      out.actions.push({ do: "seek", positionMs: hold.holdAtMs });
    }
    return out;
  }

  const end = endLimit(player.durationMs);
  const target = Math.max(0, roomPosition(room, input.durationMs, input.serverNowMs) + input.offsetMs);
  let nudging = input.nudging && player.canSetRate;
  // Both within the end margin: no seek, and a paused player stays paused only at its file's actual end.
  if (end !== null && target >= end && player.positionMs >= end) {
    setRate(rate);
    if (player.paused && player.positionMs < player.durationMs!) out.actions.push({ do: "play" });
    return out;
  }
  const drift = player.positionMs - target;
  // A catch-up seek landed ahead: the paused player waits for the room to reach it, less the time the player takes to
  // start, and then plays.
  out.catchUps = input.catchUps;
  if (input.catchingUp && player.paused && drift > 0 && player.positionMs <= input.durationMs + input.offsetMs) {
    const wait = Math.ceil(drift / rate) - play;
    if (wait <= CATCH_UP_WAIT_MAX_MS) {
      setRate(rate);
      if (wait > 0) {
        out.playInMs = wait;
        out.catchingUp = true;
      } else {
        out.actions.push({ do: "play" });
      }
      return out;
    }
  }
  if (player.buffering) {
    out.nudging = nudging;
    return out;
  }
  const size = Math.abs(drift);
  const far = size > catchUpThreshold(player);
  if (player.canSetRate) {
    if (far) nudging = false;
    else if (nudging) nudging = size >= NUDGE_EXIT_MS;
    else if (size > DEADBAND_MS) nudging = true;
  }
  if (far && cooled) {
    // A catch-up: seek to where the room will be once the seek has landed, as long as the last seek took, and wait
    // there paused. At the end margin there is nothing to wait for: play from there.
    const landing = clampLocal(
      roomPosition(room, input.durationMs, input.serverNowMs + lead) + input.offsetMs,
      player.durationMs,
    );
    const atEnd = landing === end;
    if (!player.paused && !atEnd) out.actions.push({ do: "pause" });
    setRate(rate);
    out.actions.push({ do: "seek", positionMs: landing });
    if (player.paused && atEnd) out.actions.push({ do: "play" });
    out.catchingUp = !atEnd;
    out.catchUps = input.catchUps + 1;
    return out;
  }
  // A catch-up has brought the player back only once it runs within the threshold.
  if (!far && !player.paused) out.catchUps = 0;
  setRate(nudging ? rate * (drift > 0 ? 1 - NUDGE : 1 + NUDGE) : rate);
  if (player.paused) out.actions.push({ do: "play" });
  out.nudging = nudging;
  return out;
}

// The seek cooldown: 2000 ms from the last seek's start, or after CATCH_UP_RETRIES catch-ups in a row, a backoff from
// its end that doubles with each further catch-up.
function cooldown(catchUps: number, took: number): number {
  if (catchUps < CATCH_UP_RETRIES) return SEEK_COOLDOWN_MS;
  let backoff = CATCH_UP_BACKOFF_MS;
  for (let i = CATCH_UP_RETRIES; i < catchUps && backoff < CATCH_UP_BACKOFF_MAX_MS; i++) backoff *= 2;
  return took + Math.min(backoff, CATCH_UP_BACKOFF_MAX_MS);
}

// The end margin: seeks never go past the local file's duration − 1000 ms.
function endLimit(durationMs: number | null): number | null {
  return durationMs !== null && durationMs > 0 ? Math.max(0, durationMs - END_MARGIN_MS) : null;
}

function clampLocal(x: number, durationMs: number | null): number {
  const end = endLimit(durationMs);
  return end === null ? Math.max(0, x) : Math.min(Math.max(0, x), end);
}
