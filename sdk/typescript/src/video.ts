import type { WatchParty } from "./party.ts";
import type { TimerHandle } from "./runtime.ts";
import type { PlayerAdapter } from "./types.ts";

const HAVE_CURRENT_DATA = 2;
const HAVE_FUTURE_DATA = 3;
const SEEK_GUARD_MS = 10_000;
// A seek event within this distance of the SDK's own seek target is the SDK's.
const SEEK_SLACK_MS = 50;
// While the user drags the seek bar, one seek per this many ms goes to the room (the README's "Player and resolver").
const SEEK_SPACING_MS = 250;
const NUDGE_EVENTS = ["loadeddata", "canplay", "playing", "waiting", "seeked", "durationchange", "ended", "emptied"];

/** What the SDK last commanded on an element; an element event that disagrees came from the user. */
interface Commanded {
  paused: boolean;
  rate: number;
  /** The target of the element seek the adapter started, until the `seeking` event that seek fires. */
  seekTarget: number | null;
}

/** The adapter of `video` and the record of what it was last commanded. */
function adapterFor(video: HTMLMediaElement): { adapter: PlayerAdapter; commanded: Commanded } {
  const commanded: Commanded = { paused: video.paused, rate: video.playbackRate, seekTarget: null };
  // The source of a stall that playback ran into and that a pause hasn't resolved: the element still has no data to
  // play on with, so it stays buffering until that data comes, the media ends or the source changes.
  let stalledOn: string | null = null;
  const adapter: PlayerAdapter = {
    get positionMs() {
      return Math.floor(video.currentTime * 1000);
    },
    get durationMs() {
      return Number.isFinite(video.duration) ? Math.round(video.duration * 1000) : null;
    },
    get paused() {
      return video.paused;
    },
    get buffering() {
      const starved = !video.ended && video.readyState < HAVE_FUTURE_DATA;
      if (!starved || video.currentSrc !== stalledOn) stalledOn = null;
      if (starved && !video.paused) stalledOn = video.currentSrc;
      return stalledOn !== null;
    },
    get firstFrameShown() {
      return video.readyState >= HAVE_CURRENT_DATA;
    },
    play() {
      commanded.paused = false;
      if (!video.paused) return undefined;
      const started = video.play();
      // An element allowed to play stops being paused at once (HTML): resolve then, not once playback runs, so a later
      // pause isn't queued behind buffering. One that stays paused refused to start, such as under the autoplay policy:
      // its promise rejects with the reason (NotAllowedError), and the SDK reports the player blocked.
      if (video.paused) return started;
      started.catch(() => {
        // Interrupted by a later pause.
      });
      return undefined;
    },
    pause() {
      commanded.paused = true;
      if (!video.paused) video.pause();
    },
    seek(positionMs: number) {
      if (Math.abs(video.currentTime * 1000 - positionMs) >= 1) {
        video.currentTime = positionMs / 1000;
        if (video.seeking) commanded.seekTarget = positionMs;
      }
      if (!video.seeking) return;
      // Only a seek that lands resolves. One that outlasts the guard, or whose source goes away, rejects, so the SDK
      // never takes its time for a seek's duration.
      const { promise, resolve, reject } = Promise.withResolvers<void>();
      const end = (error: Error | null) => {
        clearTimeout(guard);
        video.removeEventListener("seeked", landed);
        video.removeEventListener("emptied", emptied);
        commanded.seekTarget = null;
        if (error === null) resolve();
        else reject(error);
      };
      // A `seeked` queued before a later seek started arrives while the element still seeks: that seek hasn't landed.
      const landed = () => {
        if (!video.seeking) end(null);
      };
      const emptied = () => end(new Error("the element's source went away during the seek"));
      const guard = setTimeout(() => end(new Error(`the seek didn't land within ${SEEK_GUARD_MS} ms`)), SEEK_GUARD_MS);
      video.addEventListener("seeked", landed);
      video.addEventListener("emptied", emptied);
      return promise;
    },
    setRate(rate: number) {
      commanded.rate = rate;
      if (video.playbackRate !== rate) video.playbackRate = rate;
    },
  };
  return { adapter, commanded };
}

/**
 * Wraps an `HTMLMediaElement`, a `<video>` or `<audio>` element, in a `PlayerAdapter`.
 *
 * It does nothing else, so the element's own controls aren't routed to a party. Use it on pages the app doesn't own,
 * such as an extension's, and pass the adapter to `attachPlayer`. An app's own page uses `attachVideo` instead.
 *
 * The adapter's `play` throws when the element refuses to start, such as under the browser's autoplay policy. The
 * party then emits `playBlocked`.
 */
export function videoAdapter(video: HTMLMediaElement): PlayerAdapter {
  return adapterFor(video).adapter;
}

/**
 * Attaches an `HTMLMediaElement` to the party and routes the element's own controls to it.
 *
 * The element, a `<video>` or `<audio>` element, is wrapped in a `PlayerAdapter` as `videoAdapter` does, and attached
 * with `ref`, the `ref` of the file the element has open. Call `attachVideo` once per file, once the element has the
 * file open.
 *
 * A press on the element's native play, pause, seek or speed control becomes the matching party command. The SDK's
 * own commands are not mistaken for presses. While the user drags the seek bar, at most one `seek` per 250 ms goes to
 * the room, with the latest position, and the final position follows within 250 ms.
 *
 * Returns a cleanup function. It removes the listeners and detaches this adapter only, never a newer one. It resolves
 * with `detachPlayer`'s completion, so await it before disposing of the element. After `close()` it resolves at once,
 * so await `close()` instead.
 */
export function attachVideo<T>(party: WatchParty<T>, video: HTMLMediaElement, ref: T): () => Promise<void> {
  const { adapter, commanded } = adapterFor(video);

  const command = (run: () => void) => {
    try {
      run();
    } catch {
      // Not a member, no media or not a controller: the next step puts the player back.
    }
  };
  const onPlay = () => {
    if (!commanded.paused) return;
    // The room starts everyone together, so the element waits for the room.
    video.pause();
    command(() => party.play());
  };
  const onPause = () => {
    if (commanded.paused) return;
    // Paused either way, so the element's next play is a press. At its end the element pauses itself, and the room
    // pauses there too (SPEC.md §12.11): that isn't a press.
    commanded.paused = true;
    if (!video.ended) command(() => party.pause());
  };
  // A drag on the seek bar fires seeking for every position it passes: the first goes to the room at once, then at most
  // one per 250 ms, the latest, so the position where the drag stops goes out once its 250 ms are up.
  let seekTimer: TimerHandle | undefined;
  let draggedTo: number | null = null;
  const sendSeek = (at: number) => {
    command(() => party.seek(at));
    seekTimer = setTimeout(() => {
      seekTimer = undefined;
      const latest = draggedTo;
      draggedTo = null;
      if (latest !== null) sendSeek(latest);
    }, SEEK_SPACING_MS);
  };
  const onSeeking = () => {
    const at = Math.floor(video.currentTime * 1000);
    const target = commanded.seekTarget;
    // The first seeking event after the adapter's own write is that seek's, or the user's when it went elsewhere.
    // Either way, every later one is the user's.
    commanded.seekTarget = null;
    if (target !== null && Math.abs(at - target) <= SEEK_SLACK_MS) return;
    if (seekTimer === undefined) sendSeek(at);
    else draggedTo = at;
  };
  const onRate = () => {
    const rate = video.playbackRate;
    if (rate === commanded.rate) return;
    const before = commanded.rate;
    // Recorded before the party applies it: the SDK then sets the rate on a bound element and records that, so the
    // ratechange it causes isn't taken for the user's.
    commanded.rate = rate;
    try {
      party.setRate(rate);
    } catch {
      commanded.rate = before;
      video.playbackRate = before;
    }
  };
  const nudge = () => command(() => party.playerChanged());

  const listeners: [string, () => void][] = [
    ["play", onPlay],
    ["pause", onPause],
    ["seeking", onSeeking],
    ["ratechange", onRate],
    ...NUDGE_EVENTS.map((type): [string, () => void] => [type, nudge]),
  ];
  for (const [type, fn] of listeners) video.addEventListener(type, fn);
  party.attachPlayer(adapter, ref);

  return () => {
    for (const [type, fn] of listeners) video.removeEventListener(type, fn);
    clearTimeout(seekTimer);
    try {
      return party.detachPlayer(adapter);
    } catch {
      // The party is closed: close() released the adapter and returned the completion.
      return Promise.resolve();
    }
  };
}
