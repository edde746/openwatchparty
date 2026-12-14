import 'dart:math';

import 'room.dart';
import 'timeline.dart';

/// Tuning of the reconciliation step (SDK.md §2, §11).
const int tickMs = 500;
const int deadbandMs = 350;
const int nudgeExitMs = 150;
const int seekThresholdMs = 2000;
const int seekOnlyThresholdMs = 1000;
const double nudgeFactor = 0.04;
const int seekMarginMs = 250;
const int seekMarginMaxMs = 5000;
const int catchUpWaitMaxMs = 10000;
const int seekCooldownMs = 2000;
const int catchUpRetries = 3;
const int catchUpBackoffMs = 5000;
const int catchUpBackoffMaxMs = 30000;
const int heldSeekThresholdMs = 500;
const int endMarginMs = 1000;
const double rateTolerance = 0.001;

/// What one step reads from the adapter.
final class PlayerReading {
  const PlayerReading({
    required this.positionMs,
    required this.paused,
    required this.buffering,
    required this.durationMs,
    required this.canSetRate,
    required this.appliedRate,
    this.seekAccuracyMs = 0,
  });

  final int positionMs;
  final bool paused;
  final bool buffering;
  final int? durationMs;
  final bool canSetRate;

  /// The applied rate: the last one the SDK set on the adapter successfully, or null when it is unknown (SDK.md §10.2).
  final double? appliedRate;

  /// How far from the requested position a seek may land (SDK.md §11.2): every seek threshold is at least this, so a
  /// negative value counts as 0.
  final int seekAccuracyMs;
}

/// One adapter command a step issues.
sealed class StepAction {
  const StepAction();
}

final class PauseAction extends StepAction {
  const PauseAction();

  @override
  bool operator ==(Object other) => other is PauseAction;

  @override
  int get hashCode => 1;

  @override
  String toString() => 'pause';
}

final class PlayAction extends StepAction {
  const PlayAction();

  @override
  bool operator ==(Object other) => other is PlayAction;

  @override
  int get hashCode => 2;

  @override
  String toString() => 'play';
}

final class SetRateAction extends StepAction {
  const SetRateAction(this.rate);

  final double rate;

  @override
  bool operator ==(Object other) => other is SetRateAction && other.rate == rate;

  @override
  int get hashCode => rate.hashCode;

  @override
  String toString() => 'setRate($rate)';
}

final class SeekAction extends StepAction {
  const SeekAction(this.positionMs);

  final int positionMs;

  @override
  bool operator ==(Object other) => other is SeekAction && other.positionMs == positionMs;

  @override
  int get hashCode => positionMs.hashCode;

  @override
  String toString() => 'seek($positionMs)';
}

/// A step's actions, in the order pause, setRate, seek, play; whether the SDK nudges after it; when to step again for a
/// held start or a catch-up's wait; and the catch-up state after it.
final class StepResult {
  const StepResult(this.actions, this.nudging, this.playInMs, {this.catchingUp = false, this.catchUps = 0});

  final List<StepAction> actions;
  final bool nudging;

  /// Run a step after this many ms: the play timer of SDK.md §11.2.
  final int? playInMs;

  /// A catch-up is under way: its seek is issued, or the player waits ahead for the room.
  final bool catchingUp;

  /// The catch-up seeks in a row that haven't brought the player within the seek threshold.
  final int catchUps;
}

/// One reconciliation step (SDK.md §11.2). Local position = room position + [offsetMs]. [sinceSeekMs] is null when the
/// SDK never seeked on this adapter, [seekTookMs] when no SDK seek on it finished, and [playTookMs] when no SDK play on
/// it finished (SDK.md §11.1). [catchingUp] and [catchUps] are the catch-up state the previous step returned.
StepResult reconcileStep({
  required Phase phase,
  required int positionMs,
  required int atMs,
  required double rate,
  required int durationMs,
  required int relayNowMs,
  required int offsetMs,
  required PlayerReading player,
  required bool nudging,
  required int? sinceSeekMs,
  required int? seekTookMs,
  required int? playTookMs,
  required bool catchingUp,
  required int catchUps,
}) {
  final actions = <StepAction>[];
  if (phase == Phase.idle) return StepResult(actions, false, null);

  final took = seekTookMs ?? 0;
  final play = playTookMs ?? 0;
  // The catch-up lands where the room will be once the seek has landed and the player has started, plus a margin.
  final lead = took + play + min<int>(seekMarginMaxMs, max(seekMarginMs, (took + play) ~/ 4));
  final cooled = sinceSeekMs == null || sinceSeekMs >= _seekCooldown(catchUps, took);
  final end = _end(player.durationMs);
  int clamp(int x) => _clamp(x, end);

  void setRate(double want) {
    // An unknown applied rate is always set.
    final applied = player.appliedRate;
    if (player.canSetRate && (applied == null || (applied - want).abs() > rateTolerance)) {
      actions.add(SetRateAction(_round6(want)));
    }
  }

  final accuracy = player.seekAccuracyMs;
  final anchor = positionMs + offsetMs;
  var held = phase != Phase.playing;
  int? playInMs;
  if (phase == Phase.playing) {
    final startAt = _startAt(atMs, anchor, rate);
    if (relayNowMs < startAt) {
      held = true;
      playInMs = (startAt - relayNowMs).ceil();
    }
  }

  if (held) {
    final holdAt = clamp(anchor);
    if (!player.paused) actions.add(const PauseAction());
    setRate(rate);
    if ((player.positionMs - holdAt).abs() > max(heldSeekThresholdMs, accuracy) && cooled) {
      actions.add(SeekAction(holdAt));
    }
    return StepResult(actions, false, playInMs);
  }

  final room = positionAt(
    playing: true,
    positionMs: positionMs,
    atMs: atMs,
    rate: rate,
    durationMs: durationMs,
    t: relayNowMs,
  );
  var target = room + offsetMs;
  if (target < 0) target = 0;
  var nudge = nudging && player.canSetRate;
  // Both within the end margin: no seek, and a paused player stays paused only at its file's actual end.
  if (end != null && target >= end && player.positionMs >= end) {
    setRate(rate);
    if (player.paused && player.positionMs < player.durationMs!) actions.add(const PlayAction());
    return StepResult(actions, false, null);
  }
  final drift = player.positionMs - target;
  // A catch-up seek landed ahead: the paused player waits for the room to reach it, less the time the player takes to
  // start, and then plays.
  if (catchingUp && player.paused && drift > 0 && player.positionMs <= durationMs + offsetMs) {
    final wait = (drift / rate).ceil() - play;
    if (wait <= catchUpWaitMaxMs) {
      setRate(rate);
      if (wait > 0) return StepResult(actions, false, wait, catchingUp: true, catchUps: catchUps);
      actions.add(const PlayAction());
      return StepResult(actions, false, null, catchUps: catchUps);
    }
  }
  if (player.buffering) return StepResult(actions, nudge, null, catchUps: catchUps);

  final size = drift.abs();
  final far = size > _catchUpThreshold(player.canSetRate, accuracy);
  if (player.canSetRate) {
    if (far) {
      nudge = false;
    } else if (nudge) {
      nudge = size >= nudgeExitMs;
    } else if (size > deadbandMs) {
      nudge = true;
    }
  }
  if (far && cooled) {
    // A catch-up: seek to where the room will be once the seek has landed, as long as the last seek took, and wait
    // there paused. At the end margin there is nothing to wait for: play from there.
    final roomThen = positionAt(
      playing: true,
      positionMs: positionMs,
      atMs: atMs,
      rate: rate,
      durationMs: durationMs,
      t: relayNowMs + lead,
    );
    final landing = clamp(roomThen + offsetMs);
    final atEnd = landing == end;
    if (!player.paused && !atEnd) actions.add(const PauseAction());
    setRate(rate);
    actions.add(SeekAction(landing));
    if (player.paused && atEnd) actions.add(const PlayAction());
    return StepResult(actions, false, null, catchingUp: !atEnd, catchUps: catchUps + 1);
  }
  final factor = drift > 0 ? 1 - nudgeFactor : 1 + nudgeFactor;
  setRate(nudge ? rate * factor : rate);
  if (player.paused) actions.add(const PlayAction());
  // A catch-up has brought the player back only once it runs within the threshold.
  return StepResult(actions, nudge, null, catchUps: far || player.paused ? catchUps : 0);
}

/// Whether a player that follows the running room is too far from it to follow without a seek: past the step's seek
/// threshold, and not with the room within its file's end margin (SDK.md §10.2 rule 10, §11.2).
bool farFromRoom({
  required Room room,
  required int durationMs,
  required int relayNowMs,
  required int offsetMs,
  required int playerPositionMs,
  required int? playerDurationMs,
  required bool canSetRate,
  required int seekAccuracyMs,
}) {
  final end = _end(playerDurationMs);
  final target = max(0, room.positionAt(relayNowMs, durationMs) + offsetMs);
  if (end != null && target >= end && playerPositionMs >= end) return false;
  return (playerPositionMs - target).abs() > _catchUpThreshold(canSetRate, seekAccuracyMs);
}

/// The drift past which a running player is caught up with a seek rather than nudged or left alone (SDK.md §11.2).
int _catchUpThreshold(bool canSetRate, int seekAccuracyMs) =>
    max(canSetRate ? seekThresholdMs : seekOnlyThresholdMs, seekAccuracyMs);

/// The seek cooldown (SDK.md §11.2): 2000 ms from the last seek's start, or after [catchUpRetries] catch-ups in a row, a
/// backoff from its end that doubles with each further catch-up.
int _seekCooldown(int catchUps, int took) {
  if (catchUps < catchUpRetries) return seekCooldownMs;
  var backoff = catchUpBackoffMs;
  for (var i = catchUpRetries; i < catchUps && backoff < catchUpBackoffMaxMs; i++) {
    backoff *= 2;
  }
  return took + min(backoff, catchUpBackoffMaxMs);
}

/// Where a bound adapter holds (SDK.md §11.2): the anchor, clamped, while the room is paused or waiting, or plays but
/// local playback hasn't started at [relayNowMs]. Null in `idle` and while local playback runs.
int? holdPosition({
  required Phase phase,
  required int positionMs,
  required int atMs,
  required double rate,
  required int offsetMs,
  required int relayNowMs,
  required int? playerDurationMs,
}) {
  if (phase == Phase.idle) return null;
  final anchor = positionMs + offsetMs;
  if (phase == Phase.playing && relayNowMs >= _startAt(atMs, anchor, rate)) return null;
  return _clamp(anchor, _end(playerDurationMs));
}

/// The end margin of the local file: its duration − 1000 ms, at least 0; null when the adapter knows no duration.
int? _end(int? playerDurationMs) => playerDurationMs != null && playerDurationMs > 0
    ? (playerDurationMs - endMarginMs < 0 ? 0 : playerDurationMs - endMarginMs)
    : null;

int _clamp(int x, int? end) {
  if (x < 0) return 0;
  if (end != null && x > end) return end;
  return x;
}

/// Relay time when local playback starts in `playing`: later than [atMs] when the local position [anchor] is negative.
double _startAt(int atMs, int anchor, double rate) => atMs + (anchor < 0 ? -anchor / rate : 0.0);

double _round6(double x) => (x * 1e6).round() / 1e6;
