import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/session/host_session.dart';
import 'match_backend.dart';
import 'turn_driver.dart';

import '../../core/ai/ai.dart';
import '../../core/ai/ai_players.dart';
import '../../core/models/card.dart';
import '../../core/models/game_state.dart';
import '../../core/models/player.dart';
import '../../core/rules/game_command.dart';
import '../../core/rules/game_engine.dart';
import '../../core/rules/game_event.dart';
import '../../core/session/client_session.dart';
import '../../core/rules/game_random.dart';
import '../audio/sound_service.dart';
import '../theme/gwent_colors.dart';

/// A choice the UI must collect before a card can be played.
sealed class PendingChoice {
  const PendingChoice();
}

class RowChoice extends PendingChoice {
  const RowChoice(this.rows);
  final List<CardRow> rows;
}

enum TargetKind { battlefield, graveyard, hand, deck }

class TargetChoice extends PendingChoice {
  const TargetChoice(this.targets, this.kind, {this.requiredCount = 1});
  final List<CardInstance> targets;
  final TargetKind kind;

  /// How many cards the player must pick before confirming.
  final int requiredCount;
}

/// Bridges the rules engine to the widget tree.
///
/// Owns the local player's interaction state (selected card, pending target)
/// and drives the AI opponent with small delays so its moves are readable.
///
/// In [hotseat] mode two humans share the device: the local seat follows the
/// turn and the UI asks them to pass the device before the next hand is shown.
///
/// Longer than the 500-line guideline on purpose: every method here acts on the
/// same selection state, so splitting it would only scatter that state.
class GameController extends ChangeNotifier {
  GameController({
    required DeckDefinition humanDeck,
    required DeckDefinition opponentDeck,
    required Difficulty difficulty,
    String opponentName = 'Opponent',
    int localSeat = 0,
    bool hotseat = false,
    int? seed,
    SoundService? sounds,
  }) : this._(
         sounds: sounds,
         EngineBackend(
           GameEngine(
             firstDeck: humanDeck,
             secondDeck: opponentDeck,
             difficulty: difficulty,
             random: seed == null ? null : GameRandom(seed),
           ),
         ),
         localSeat: localSeat,
         opponentName: opponentName,
         hotseat: hotseat,
       );

  /// Creates a controller for a guest: it renders the projections the host
  /// sends and forwards commands through [session].
  factory GameController.remote({
    required ClientSession session,
    required int localSeat,
  }) => GameController._(
    SessionBackend(session, localSeat: localSeat),
    localSeat: localSeat,
    driveOpponent: false,
  );

  /// Creates a controller for the host of a LAN match.
  ///
  /// The engine comes from [session]; the other seat is a remote human, so no
  /// AI is driven.
  factory GameController.host(HostSession session, {int localSeat = 0}) {
    if (session.engine == null) {
      throw StateError('the host session has not started a match yet');
    }
    return GameController._(
      EngineBackend.host(session),
      localSeat: localSeat,
      driveOpponent: false,
    );
  }

  /// Resumes a match from a snapshot produced by [snapshot] using the given
  /// snapshot (which already carries the player names and who is human).
  factory GameController.resume(
    Map<String, dynamic> snapshot, {
    int localSeat = 0,
    SoundService? sounds,
  }) {
    final hotseat = isHotseatSnapshot(snapshot);
    final engine = GameEngine.fromJson(snapshot);
    final controller = GameController._(
      EngineBackend(engine),
      localSeat: hotseat ? _seatToAct(engine.state) : localSeat,
      hotseat: hotseat,
      sounds: sounds,
    );
    // Whoever reopens the app must not see the other player's hand.
    if (hotseat) controller._pendingSeat = controller._localSeat;
    controller._runAiMulligan();
    controller._driver.onStateChanged();
    return controller;
  }

  static int _seatToAct(GameState state) => state.phase == GamePhase.mulligan
      ? state.players.firstWhere((p) => !p.mulliganDone).index
      : state.currentPlayer;

  GameController._(
    this._backend, {
    required int localSeat,
    this.hotseat = false,
    bool driveOpponent = true,
    String? opponentName,
    this._sounds,
  }) : _localSeat = localSeat,
       difficulty = _backend.state.players[localSeat].difficulty {
    _ai = createAi(difficulty);
    final engine = _backend is EngineBackend ? _backend.engine : null;
    _backend.onChanged = _onPeerChange;
    // The engine is seat agnostic; the presentation marks which seats humans
    // control. In hotseat play both of them are.
    if (hotseat) {
      for (final player in _backend.state.players) {
        player.isHuman = true;
      }
    } else if (engine != null) {
      _backend.state.players[localSeat].isHuman = true;
      if (opponentName != null) {
        _backend.state.players[_backend.state.opponentOf(localSeat)].name =
            opponentName;
      }
    }
    // Only a client that owns the engine has seats to drive; a guest waits for
    // the host's projections.
    _driver = engine == null || hotseat || !driveOpponent
        ? const IdleTurnDriver()
        : LocalAiDriver(
            engine: engine,
            seat: _backend.state.opponentOf(localSeat),
            ai: _ai,
            onApplied: () {
              _drainEvents();
              if (!_disposed) notifyListeners();
            },
            onThinkingChanged: (value) {
              isAiThinking = value;
              if (!_disposed) notifyListeners();
            },
          );
  }

  final MatchBackend _backend;

  /// Sound effects for local matches. Borrowed, not owned: the caller (the app)
  /// disposes the service so it survives across matches.
  final SoundService? _sounds;

  /// The authoritative engine, when this client owns the match.
  GameEngine? get engine =>
      _backend is EngineBackend ? _backend.engine : null;

  /// True when two humans share this device.
  final bool hotseat;

  int _localSeat;

  /// Seat the device is currently showing.
  int get localSeat => _localSeat;

  int? _pendingSeat;

  /// Seat waiting for the device, when [hotseat] is on and the turn moved to
  /// the other player. The UI must hide the board until it is confirmed.
  int? get pendingSeat => _pendingSeat;

  /// Whether the other side is reachable; false while a remote peer is gone.
  bool get opponentOnline => _backend.opponentOnline;

  final Difficulty difficulty;
  late final AiPlayer _ai;
  late final TurnDriver _driver;

  final List<CardInstance> redrawPicks = [];

  /// Whether a lone Scoia'tael player wants the first turn.
  bool goFirst = true;

  /// Opponent cards the local leader just uncovered (Emhyr, Emperor of
  /// Nilfgaard), until the UI takes them.
  List<CardInstance> _revealed = const [];

  CardInstance? selectedCard;
  PendingChoice? pendingChoice;
  bool isAiThinking = false;
  bool _disposed = false;
  List<CardInstance> _destroyerDiscard = const [];

  final Map<int, int> _flashCounters = {};
  final Map<int, Color> _flashColors = {};

  /// Per-card effect counter; increments every time an ability affects the card.
  int flashCounter(int uid) => _flashCounters[uid] ?? 0;

  /// Colour of the last ability that affected the card, or null.
  Color? flashColorFor(int uid) => _flashColors[uid];

  /// True while the player is choosing cards for a leader ability.
  bool get isChoosingForLeader => pendingChoice != null && selectedCard == null;

  GameState get state => _backend.state;
  PlayerState get human => state.players[_localSeat];
  PlayerState get opponent => state.players[state.opponentOf(_localSeat)];
  bool get isMulligan =>
      state.phase == GamePhase.mulligan && !human.mulliganDone;
  bool get isGameOver => state.phase == GamePhase.gameOver;

  /// True while this seat may act.
  bool get isLocalTurn =>
      state.phase == GamePhase.playing && state.currentPlayer == localSeat;

  /// True while any other seat is acting.
  bool get isRemoteTurn =>
      state.phase == GamePhase.playing && state.currentPlayer != localSeat;

  /// Only a Scoia'tael player facing another faction picks who starts.
  bool get canChooseFirstPlayer =>
      isMulligan &&
      human.faction == CardFaction.scoiatael &&
      opponent.faction != CardFaction.scoiatael;

  void setGoFirst(bool value) {
    goFirst = value;
    notifyListeners();
  }

  /// Returns the cards revealed to this player once, clearing them.
  List<CardInstance> takeRevealed() {
    final cards = _revealed;
    _revealed = const [];
    return cards;
  }

  int get redrawsLeft => GameEngine.maxRedraws - human.redraws;

  /// Accepts the pending device hand-over and switches the visible seat.
  void confirmSeatSwitch() {
    final seat = _pendingSeat;
    if (seat == null) return;
    _localSeat = seat;
    _pendingSeat = null;
    selectedCard = null;
    pendingChoice = null;
    notifyListeners();
  }

  /// Hands the device over to [seat] when hotseat play moved the turn.
  void _syncHotseat() {
    if (!hotseat) return;
    if (state.phase == GamePhase.mulligan) {
      final next = state.players.where((p) => !p.mulliganDone);
      if (next.length == 1 && next.single.index != _localSeat) {
        _pendingSeat = next.single.index;
      }
      return;
    }
    if (state.phase != GamePhase.playing) return;
    final current = state.currentPlayer;
    if (current == _localSeat || state.players[current].passed) return;
    _pendingSeat = current;
  }

  /// The other side of a LAN match moved, left or came back.
  void _onPeerChange() {
    if (_disposed) return;
    _drainEvents();
    if (!_backend.isAuthoritative) _rebindSelection();
    notifyListeners();
  }

  /// Every projection carries new card instances, so a guest's selection has to
  /// follow its cards by id.
  void _rebindSelection() {
    CardInstance? current(CardInstance card) =>
        human.hand.where((c) => c.uid == card.uid).firstOrNull;
    final picks = redrawPicks.map(current).nonNulls.toList();
    redrawPicks
      ..clear()
      ..addAll(picks);
    final selected = selectedCard;
    if (selected == null) return;
    selectedCard = current(selected);
    if (selectedCard == null) pendingChoice = null;
  }

  /// Starts the match and enters the mulligan phase.
  void start() {
    _backend.startMatch();
    _runAiMulligan();
    _drainEvents();
    notifyListeners();
  }

  /// Redraws the opening hand of every seat this client does not control.
  void _runAiMulligan() {
    if (hotseat || !_backend.isAuthoritative) return;
    if (state.phase != GamePhase.mulligan) return;
    for (final player in state.players) {
      if (player.isHuman || player.mulliganDone) continue;
      for (var i = 0; i < GameEngine.maxRedraws; i++) {
        final order = _backend.mulliganDiscards(player);
        if (order.isEmpty) break;
        final card = order.first;
        if (card.baseStrength >= 15) break;
        if (!_backend.redraw(player.index, card)) break;
      }
      _backend.finishMulligan(player.index);
    }
  }

  /// Whether [card] may be played right now (used to dim cards).
  bool canPlayCard(CardInstance card) =>
      _backend.canPlayCard(human.index, card);

  /// Serializes the current match so it can be resumed later; null when this
  /// client does not own the state (a remote guest).
  Map<String, dynamic>? snapshot() => _backend.snapshot();

  // ---------------------------------------------------------------------------
  // Mulligan
  // ---------------------------------------------------------------------------

  void toggleRedraw(CardInstance card) {
    if (!isMulligan) return;
    if (!redrawPicks.remove(card)) {
      if (redrawPicks.length >= redrawsLeft) return;
      redrawPicks.add(card);
    }
    notifyListeners();
  }

  void confirmMulligan() {
    if (!isMulligan) return;
    for (final card in redrawPicks) {
      _backend.redraw(human.index, card);
    }
    redrawPicks.clear();
    if (canChooseFirstPlayer) {
      _backend.apply(
        ChooseFirstPlayerCommand(
          player: human.index,
          firstPlayer: goFirst ? human.index : opponent.index,
        ),
      );
    }
    _backend.finishMulligan(human.index);
    _drainEvents();
    _syncHotseat();
    notifyListeners();
    _driver.onStateChanged();
  }

  // ---------------------------------------------------------------------------
  // Human actions
  // ---------------------------------------------------------------------------

  void selectCard(CardInstance? card) {
    selectedCard = card;
    pendingChoice = null;
    notifyListeners();
  }

  void clearSelection() {
    selectedCard = null;
    pendingChoice = null;
    _destroyerDiscard = const [];
    notifyListeners();
  }

  /// Plays the selected card, asking for a row or target when required.
  void playSelected({CardRow? row, CardInstance? target}) {
    final card = selectedCard;
    if (card == null) return;
    if (!_backend.canPlayCard(human.index, card)) return;

    if (_needsRow(card) && row == null) {
      pendingChoice = RowChoice(_rowOptions(card));
      notifyListeners();
      return;
    }
    if (card.hasAbility(Ability.decoy) && target == null) {
      final targets = _ownBattlefieldUnits();
      pendingChoice = TargetChoice(targets, TargetKind.battlefield);
      notifyListeners();
      return;
    }
    if (card.hasAbility(Ability.medic) &&
        target == null &&
        !state.randomRespawn) {
      final graveyard = human.graveyard.where((c) => c.isUnit).toList();
      if (graveyard.isNotEmpty) {
        pendingChoice = TargetChoice(graveyard, TargetKind.graveyard);
        notifyListeners();
        return;
      }
    }

    final played = _backend.playCard(
      human.index,
      card,
      targetRow: row,
      target: target,
    );
    if (!played) return;
    _afterHumanAction();
  }

  void pass() {
    if (!isLocalTurn) return;
    _backend.pass(human.index);
    _afterHumanAction();
  }

  void activateLeader() {
    if (!isLocalTurn || !human.leaderAvailable) return;
    switch (human.leader.abilities.first) {
      case 'eredin_destroyer':
        final required = human.hand.length < 2 ? human.hand.length : 2;
        if (required == 0) {
          // Nothing to discard: go straight to the draw.
          _startDestroyerDraw();
          return;
        }
        pendingChoice = TargetChoice(
          List.of(human.hand),
          TargetKind.hand,
          requiredCount: required,
        );
        notifyListeners();
        return;
      case 'emhyr_relentless':
        final targets = opponent.graveyard.where((c) => c.isUnit).toList();
        if (targets.isEmpty) break;
        pendingChoice = TargetChoice(targets, TargetKind.graveyard);
        notifyListeners();
        return;
      case 'eredin_bringer_of_death':
        final targets = human.graveyard.where((c) => c.isUnit).toList();
        if (targets.isEmpty) break;
        pendingChoice = TargetChoice(targets, TargetKind.graveyard);
        notifyListeners();
        return;
      case 'eredin_king':
        // A guest cannot see its deck, so there the host picks the card.
        final weather = human.deck.where((c) => c.isWeather).toList();
        if (weather.isEmpty) break;
        pendingChoice = TargetChoice(weather, TargetKind.deck);
        notifyListeners();
        return;
      default:
        break;
    }
    _backend.activateLeader(human.index);
    _afterHumanAction();
  }

  /// Resolves a [TargetChoice] collected by the UI.
  ///
  /// For card-driven choices (Decoy, Medic) the selection is forwarded to
  /// [playSelected]; for leader abilities it completes the activation.
  void chooseTargets(List<CardInstance> targets) {
    if (targets.isEmpty) return;
    if (selectedCard != null) {
      playSelected(target: targets.first);
      return;
    }
    final choice = pendingChoice;
    if (choice is! TargetChoice) return;
    switch (choice.kind) {
      case TargetKind.hand:
        _destroyerDiscard = targets.take(choice.requiredCount).toList();
        _startDestroyerDraw();
        return;
      case TargetKind.deck:
        _backend.activateLeader(
          human.index,
          discard: _destroyerDiscard,
          deckPick: targets.first,
        );
        _afterHumanAction();
        return;
      case TargetKind.graveyard:
      case TargetKind.battlefield:
        _backend.activateLeader(human.index, target: targets.first);
        _afterHumanAction();
        return;
    }
  }

  void _finishDestroyer() {
    _backend.activateLeader(human.index, discard: _destroyerDiscard);
    _afterHumanAction();
  }

  /// Asks the player which card to draw after the Destroyer of Worlds discard,
  /// or resolves immediately when the deck is empty.
  void _startDestroyerDraw() {
    final deck = List.of(human.deck);
    if (deck.isEmpty) {
      _finishDestroyer();
      return;
    }
    pendingChoice = TargetChoice(deck, TargetKind.deck);
    notifyListeners();
  }

  void _afterHumanAction() {
    selectedCard = null;
    pendingChoice = null;
    _destroyerDiscard = const [];
    _drainEvents();
    _syncHotseat();
    notifyListeners();
    _driver.onStateChanged();
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  bool _needsRow(CardInstance card) =>
      card.row == CardRow.agile || card.usesRowSpecialSlot;

  List<CardRow> _rowOptions(CardInstance card) {
    if (card.usesRowSpecialSlot) {
      return CardRow.combatRows
          .where((row) => !state.rowState(human.index, row).hasSpecial)
          .toList();
    }
    return const [CardRow.close, CardRow.ranged];
  }

  List<CardInstance> _ownBattlefieldUnits() {
    final units = <CardInstance>[];
    for (final row in state.rowsFor(human.index)) {
      units.addAll(row.cards.where((c) => c.isUnit));
    }
    return units;
  }

  void _drainEvents() {
    final events = _backend.takeEvents();
    if (events.isNotEmpty) unawaited(_sounds?.handle(events) ?? Future<void>.value());
    for (final event in events) {
      if (event is AbilityTriggered && event.cards.isNotEmpty) {
        if (event.ability == 'emhyr_emperor') {
          if (event.player == _localSeat) _revealed = event.cards;
          continue;
        }
        final color = GwentColors.abilityEffect(event.ability);
        for (final card in event.cards) {
          _flashCounters[card.uid] = (_flashCounters[card.uid] ?? 0) + 1;
          _flashColors[card.uid] = color;
        }
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _backend.onChanged = null;
    _driver.dispose();
    _backend.dispose();
    super.dispose();
  }
}
