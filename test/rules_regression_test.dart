import 'package:flutter_test/flutter_test.dart';
import 'package:gwent_go/core/ai/ai.dart';
import 'package:gwent_go/core/ai/ai_players.dart';
import 'package:gwent_go/core/models/card.dart';
import 'package:gwent_go/core/models/game_state.dart';
import 'package:gwent_go/core/rules/game_command.dart';
import 'package:gwent_go/core/rules/game_engine.dart';

import 'support/engine_harness.dart';

/// Puts [id] on [row] of [owner]'s side.
CardInstance place(GameEngine engine, int owner, CardRow row, String id) {
  final card = makeCard(id, owner: owner);
  engine.state.rowState(owner, row).cards.add(card);
  return card;
}

Iterable<String> idsOn(GameEngine engine, int owner, CardRow row) =>
    engine.state.rowState(owner, row).cards.map((c) => c.id);

void endRound(GameEngine engine) {
  engine.pass(engine.state.currentPlayer);
  engine.pass(engine.state.currentPlayer);
}

void main() {
  group('Round end', () {
    test('a drawn round costs both players a gem', () {
      final engine = harness();
      endRound(engine);
      expect(engine.state.players.map((p) => p.roundsLost), [1, 1]);
    });

    test('empty hands end in a drawn match instead of looping forever', () {
      final engine = harness();
      for (final player in engine.state.players) {
        player.hand.clear();
        player.deck.clear();
        player.leaderUsed = true;
      }
      engine.pass(engine.state.currentPlayer);
      engine.pass(engine.state.currentPlayer);
      expect(engine.state.isOver, isTrue);
      expect(engine.state.matchWinner, isNull);
    });

    test('an Avenger leaving the board summons for the next round', () {
      final engine = harness();
      place(engine, 0, CardRow.ranged, 'cow');
      endRound(engine);
      expect(engine.state.roundNumber, 2);
      expect(idsOn(engine, 0, CardRow.close), ['chort']);
    });

    test('a summoned card vanishes instead of being discarded', () {
      final engine = harness();
      place(engine, 0, CardRow.ranged, 'cow');
      place(engine, 0, CardRow.close, 'geralt');
      endRound(engine);
      endRound(engine);
      expect(
        engine.state.players[0].graveyard.map((c) => c.id),
        isNot(contains('chort')),
      );
    });

    test('Skellige revives resolve their abilities', () {
      final engine = harness(
        humanFaction: CardFaction.skellige,
        humanLeader: 'crach_an_craite',
      );
      // One round each, so a third one is played.
      place(engine, 0, CardRow.close, 'geralt');
      endRound(engine);
      place(engine, 1, CardRow.close, 'geralt');
      engine.state.players[0].graveyard
        ..clear()
        ..add(makeCard('stennis', owner: 0));
      setDeck(engine, 0, ['ciri', 'triss']);
      final hand = engine.state.players[0].hand.length;
      endRound(engine);

      // The revived spy crosses the board, changes side and draws two.
      expect(engine.state.roundNumber, 3);
      final spy = engine.state.rowState(1, CardRow.close).cards.single;
      expect(spy.id, 'stennis');
      expect(spy.owner, 1);
      expect(engine.state.players[0].hand, hasLength(hand + 2));
    });
  });

  group('Abilities', () {
    test('Clan Dimun Pirate scorches the board but spares itself', () {
      final engine = harness();
      setTurn(engine, 0);
      setHand(engine, 0, ['dimun_pirate', 'geralt']);
      place(engine, 1, CardRow.close, 'nekker');
      place(engine, 1, CardRow.close, 'fiend');
      engine.playCard(0, engine.state.players[0].hand.first);
      expect(idsOn(engine, 1, CardRow.close), ['nekker']);
      expect(idsOn(engine, 0, CardRow.ranged), ['dimun_pirate']);
    });

    test('King of Temeria plays a Fog, never a Storm', () {
      final engine = harness(humanLeader: 'foltest_silver');
      setTurn(engine, 0);
      setDeck(engine, 0, ['storm', 'fog']);
      expect(engine.activateLeader(0), isTrue);
      expect(engine.state.weatherCards.map((c) => c.id), ['fog']);
    });

    test('King of the Wild Hunt plays the chosen weather', () {
      final engine = harness(
        humanFaction: CardFaction.monsters,
        humanLeader: 'eredin_copper',
      );
      setTurn(engine, 0);
      setDeck(engine, 0, ['frost', 'rain']);
      engine.activateLeader(0, deckPick: engine.state.players[0].deck.last);
      expect(engine.state.weatherCards.map((c) => c.id), ['rain']);
    });

    test('Destroyer of Worlds always costs two cards', () {
      final engine = harness(
        humanFaction: CardFaction.monsters,
        humanLeader: 'eredin_gold',
      );
      setTurn(engine, 0);
      setHand(engine, 0, ['geralt', 'ciri', 'yennefer']);
      setDeck(engine, 0, ['fiend']);
      final once = engine.state.players[0].hand.first;
      engine.activateLeader(0, discard: [once, once]);
      expect(engine.state.players[0].graveyard, hasLength(2));
      expect(engine.state.players[0].hand, hasLength(2));
    });
  });

  test('a seat cannot pass out of turn', () {
    final engine = harness();
    setTurn(engine, 0);
    final result = engine.apply(const PassCommand(1));
    expect((result as CommandRejected).reason, CommandRejection.notYourTurn);
    expect(engine.state.players[1].passed, isFalse);
  });

  test('a horn without a free row is not playable', () {
    final engine = harness();
    setTurn(engine, 0);
    setHand(engine, 0, ['horn', 'geralt']);
    for (final row in engine.state.rowsFor(0)) {
      row.special = makeCard('horn');
    }
    final horn = engine.state.players[0].hand.first;
    expect(engine.canPlayCard(0, horn), isFalse);
  });

  test('refresh marks the leading player', () {
    final engine = harness();
    setTurn(engine, 0);
    setHand(engine, 0, ['geralt', 'ciri']);
    engine.playCard(0, engine.state.players[0].hand.first);
    expect(engine.state.players.map((p) => p.isWinning), [true, false]);
  });

  group('AI', () {
    test('Normal stops once the round is secured', () {
      final engine = harness();
      setTurn(engine, 1);
      setHand(engine, 1, ['fiend', 'gryffin']);
      place(engine, 1, CardRow.close, 'geralt');
      engine.state.players[0].passed = true;
      for (var i = 0; i < 20; i++) {
        final action = NormalAi().decide(engine, engine.state.players[1]);
        expect(action, isA<AiPass>());
      }
    });

    test('Easy skips a Decoy that has no target', () {
      final engine = harness();
      setTurn(engine, 1);
      setHand(engine, 1, ['decoy', 'frost']);
      final action = EasyAi().decide(engine, engine.state.players[1]);
      expect((action as AiPlayCard).card.id, 'frost');
    });
  });

  test('self-play never exceeds three rounds', () {
    for (var seed = 0; seed < 40; seed++) {
      final engine = harness(seed: seed);
      final ai = NormalAi();
      var guard = 0;
      while (engine.state.phase == GamePhase.playing && guard++ < 200) {
        final seat = engine.state.currentPlayer;
        final action = ai.decide(engine, engine.state.players[seat]);
        final applied = switch (action) {
          AiPlayCard(:final card, :final targetRow, :final target) =>
            engine.playCard(seat, card, targetRow: targetRow, target: target),
          AiActivateLeader(:final deckPick) =>
            engine.activateLeader(seat, deckPick: deckPick),
          AiPass() => false,
        };
        // Every proposed move must be legal: a rejection means a forced pass.
        expect(applied || action is AiPass, isTrue);
        if (!applied) engine.pass(seat);
      }
      expect(engine.state.isOver, isTrue);
      expect(engine.state.roundHistory.length, inInclusiveRange(2, 3));
    }
  });
}
