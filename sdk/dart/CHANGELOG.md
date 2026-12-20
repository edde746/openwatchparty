# Changelog

## 1.4.0

- `setMedia` takes `autoplay`, true by default. With `autoplay: false`, the room loads the new media and then waits paused at its position once everyone is ready, instead of playing, and a `play()` starts it. While the room waits, `room.autoplay` is false. This takes effect once the relay runs 1.4.0; an older relay plays the media as before.
- The host can let every participant set and clear the media with `setMediaControl(Control.everyone)`, separately from `setControl`. `room.mediaControl` holds the setting, and `state.canSetMedia` tells whether this party may call `setMedia` and `clearMedia`, which now check it instead of the host role. A `setMedia` that waits behind the one in flight, or that a drop left unanswered, goes out only while the party may still set the media. This needs a relay that runs 1.4.0; an older relay refuses `setMediaControl` with `unsupported`.
- Apps that advance to the next episode on their own should keep doing so only when `state.isHost` is true, so that the end of an episode brings one `setMedia` even when everyone may set the media.

## 1.3.0

- After a seek, a pause or a stall, the room now waits for this player to report `ready` at the new position, instead of counting a `ready` it sent before. Each status carries the `holdRev` of the snapshot it follows, and the first one for a new hold goes out at once. This takes effect once the relay runs 1.3.0; with an older relay, nothing changes.
- A player that takes seconds to start after `play` no longer catches up forever. The SDK now times each `play` it issues as it times seeks, leads a catch-up by both, and starts the paused player that much early, so it is running when the room reaches it.
- Attaching the attached adapter with another `ref` drops the commands still queued for its old file, so a seek or `play` meant for one file never runs on the next one.
- A catch-up whose seeks take longer than 10 seconds now converges: the whole seek and play time counts toward the lead, and only the margin on top is capped, at 5 seconds.
- The last second of a file limits seeks only. A paused player in it starts with the room, and stays paused only at its file's actual end.
- The player reports `loading`, not `ready`, while it is too far from the running room to follow without a seek, also before that seek is queued.
- A local `pause`, `seek` or `setRate` is no longer undone by an older snapshot: only the room change that answers this party's own command ends its hold, and a drop doesn't. A `pause` of a room that is already paused, which the relay doesn't answer, holds until the relay answers this party's own `play` after it.
- When `setRate` throws, the SDK no longer takes the rate as applied, and sets it again on the next step. An adapter that gains rate control is set to the room's rate.
- A player nudged to 0.96 or 1.04 gets the room's rate back when it is released, also after it was unbound first.
- A resume that the relay replaces or ends before its first clock sample now ends the party as `replaced`, or with the room's reason, instead of trying to resume again.
- After a relay restored an older state, a resume that brings other media under the same epoch number starts that media as a new epoch, instead of keeping the old file's choice and offset.
- A party whose relay answers every ping too slowly to give a clock sample no longer stays connected without following the room: 10 seconds after `create` or `join` without a sample, it reconnects, and ends `lost` when the resume window passes.
- One `setMedia` is in flight at a time. A further call waits until the relay answers the last one, and the latest such call is then sent, also after a resume. Sharing two titles in quick succession no longer loses the second one on a drop, and `clearMedia` drops a call still waiting.
- Only the snapshot that starts this party's own `setMedia` epoch answers it. A `clearMedia`, or media another host set, no longer counts as the answer. A `setMedia` followed by `clearMedia` isn't sent again when a resume finds it unanswered, and a `setMedia` made after that `clearMedia` goes out instead.

## 1.2.1

- No change in the Dart SDK. The version follows the other SDKs, whose 1.2.1 fixes don't apply to Dart.

## 1.2.0

- A catch-up seek now lands where the room will be once the seek is done. The SDK times each seek it issues and leads the next one by that time plus a quarter, then waits paused for the room and starts with it. A player whose seeks take seconds, such as one streaming from a remote server, now catches up in at most two seeks instead of seeking again and again. After three catch-ups in a row that land behind, the next one waits for a backoff of 5 to 30 seconds.

## 1.1.0

- `join(code, create: true)` makes the room when no room has the code, and the party is its host. Apps use it to bring a group back to a code they used before.

## 1.0.0

The first release. It implements the client behaviour in [`spec/SDK.md`](../../spec/SDK.md).

- `WatchParty`, with `create`, `join`, `leave` and `close`. It takes an optional resolver, and you can inject `connect`, `nowMs` and `random`.
- `Relays.public()` for the public relays, with background and forced refresh and an injectable `httpGet`. `Relays.at(baseUrl)` for one self-hosted relay.
- Broadcast `states` and `events`.
- Resolver matching with probes, and the mismatch flow.
- A `PlayerAdapter` that apps extend. Its `play` throws when the player refuses to start, and the SDK then reports `loading` and emits `PlayBlockedEvent`.
- `detachPlayer` and `close` return release completions.
- `parseMedia`, which decodes media descriptors.
- Playback controls: `play`, `pause`, `seek` and `setRate`, and a local `setOffset`.
- Host controls: `setMedia`, `clearMedia`, `setControl`, `transferHost`, `kick`, `lock` and `end`.
- Reconnect and resume after a drop. A `setMedia` lost on the drop is sent again while the party is still host.
- `PartyException` errors with `ErrorCode` constants.
- Pure Dart from 3.4. It runs on native platforms, on the web and in Flutter apps.
- A test suite that runs every table in `conformance/vectors/`.
