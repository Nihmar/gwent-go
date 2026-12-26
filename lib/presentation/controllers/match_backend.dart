import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../core/models/card.dart';
import '../../core/models/game_state.dart';
import '../../core/models/player.dart';
import '../../core/rules/game_command.dart';
import '../../core/rules/game_engine.dart';
import '../../core/rules/game_event.dart';
import '../../core/rules/game_projection.dart';
import '../../core/session/client_session.dart';
import '../../core/session/host_session.dart';
import '../../core/session/session_event.dart';

/// What the game controller needs from whoever owns the match.
///
/// Two implementations exist: [EngineBackend] for a match this client owns
/// (single player or hotseat) and [SessionBackend] for a guest that renders the
/// host's projections and forwards commands.
abstract class MatchBackend {
  /// State the widgets render.
  GameState get state;

  /// True when this side owns the authoritative engine.
  bool get isAuthoritative;

  /// False while the other side is unreachable. Always true locally.
  bool get opponentOnline;

  /// Notified when the state changed outside a local action (remote views).
  set onChanged(VoidCallback? listener);

  /// Deals the opening hands and enters the mulligan phase.
  void startMatch();

  /// Applies or forwards [command].
  CommandResult apply(GameCommand command);

  /// Events produced by the last action; empty for a remote guest.
  List<GameEvent> takeEvents();

  /// Snapshot for pause/resume, when this side can produce one.
  Map<String, dynamic>? snapshot();

  /// Discard order for a seat's mulligan; empty when this side cannot compute
  /// it (the guest leaves the first player's redraws to its own UI).
  List<CardInstance> mulliganDiscards(PlayerState player);

  /// Whether [card] may be played by [player] right now.
  bool canPlayCard(int player, CardInstance card) =>
      GameEngine.canPlayCardIn(state, player, card);

  bool redraw(int player, CardInstance card) =>
      apply(RedrawCommand(player: player, cardUid: card.uid)).accepted;

  bool finishMulligan(int player) =>
      apply(FinishMulliganCommand(player)).accepted;

  bool playCard(
    int player,
    CardInstance card, {
    CardRow? targetRow,
    CardInstance? target,
  }) => apply(
    PlayCardCommand(
      player: player,
      cardUid: card.uid,
      targetRow: targetRow,
      targetUid: target?.uid,
    ),
  ).accepted;

  void pass(int player) => apply(PassCommand(player));

  bool activateLeader(
    int player, {
    CardRow? targetRow,
    CardInstance? target,
    List<CardInstance>? discard,
    CardInstance? deckPick,
  }) => apply(
    ActivateLeaderCommand(
      player: player,
      targetRow: targetRow,
      targetUid: target?.uid,
      discardUids: [for (final card in discard ?? const []) card.uid],
      deckPickUid: deckPick?.uid,
    ),
  ).accepted;

  void dispose();
}

/// Backend backed by the local rules engine.
class EngineBackend extends MatchBackend {
  EngineBackend(this.engine) : _submit = engine.apply;

  /// Backend for the host of a LAN match.
  ///
  /// Commands go through [session] rather than straight to its engine, because
  /// the session is what sends the guest a fresh view after each one.
  EngineBackend.host(HostSession session)
    : engine = session.engine!,
      _submit = session.submit,
      _opponentOnline = session.guestOnline {
    _peerEvents = session.events.listen(_onPeerEvent);
  }

  final GameEngine engine;
  final CommandResult Function(GameCommand command) _submit;

  StreamSubscription<SessionEvent>? _peerEvents;
  VoidCallback? _onPeerChanged;
  bool _opponentOnline = true;

  /// Follows the guest: its moves change the shared engine, and its absence
  /// has to be shown so the board does not just look frozen.
  void _onPeerEvent(SessionEvent event) {
    _opponentOnline = switch (event) {
      SessionPeerLost() || SessionFailed() => false,
      SessionReady() => true,
      _ => _opponentOnline,
    };
    _onPeerChanged?.call();
  }

  @override
  GameState get state => engine.state;

  @override
  bool get isAuthoritative => true;

  @override
  bool get opponentOnline => _opponentOnline;

  @override
  set onChanged(VoidCallback? listener) => _onPeerChanged = listener;

  @override
  void startMatch() => engine.startMatch();

  @override
  CommandResult apply(GameCommand command) => _submit(command);

  @override
  List<GameEvent> takeEvents() => engine.takeEvents();

  @override
  Map<String, dynamic>? snapshot() => engine.toJson();

  @override
  List<CardInstance> mulliganDiscards(PlayerState player) =>
      engine.mulliganDiscards(player);

  @override
  void dispose() {
    _peerEvents?.cancel();
    _peerEvents = null;
  }
}

/// Backend backed by a session client: the peer owns the rules.
class SessionBackend extends MatchBackend {
  SessionBackend(this.session, {required this.localSeat}) {
    _subscription = session.events.listen((event) {
      switch (event) {
        // A view is the proof the peer is back: the host resyncs a returning
        // guest with a fresh projection.
        case SessionViewUpdated():
          _state = null;
          if (!_opponentOnline) _opponentOnline = true;
          onChanged?.call();
        // Only a reconnect can bring the host back.
        case SessionPeerLost() || SessionFailed():
          if (_opponentOnline) {
            _opponentOnline = false;
            onChanged?.call();
          }
        default:
          break;
      }
    });
  }

  final ClientSession session;
  final int localSeat;

  late final StreamSubscription<SessionEvent> _subscription;
  VoidCallback? onChanged;
  GameState? _state;

  @override
  GameState get state => _state ??= _decode();

  GameState _decode() {
    final view = session.view;
    if (view == null) {
      throw StateError('the session has not received a view yet');
    }
    final decoded = decodeProjection(view);
    // The host sends the same payload to every seat; the local one marks
    // itself so the UI knows which side is "you".
    decoded.players[localSeat].isHuman = true;
    return decoded;
  }

  @override
  bool get isAuthoritative => false;

  @override
  bool get opponentOnline => _opponentOnline;
  bool _opponentOnline = true;

  /// The match already started on the host.
  @override
  void startMatch() {}

  @override
  CommandResult apply(GameCommand command) {
    // Optimistic: the host validates and answers with a view or a rejection.
    session.submit(command);
    return const CommandAccepted();
  }

  @override
  List<GameEvent> takeEvents() => const [];

  @override
  Map<String, dynamic>? snapshot() => null;

  @override
  List<CardInstance> mulliganDiscards(PlayerState player) => const [];

  @override
  void dispose() {
    _subscription.cancel();
  }
}
