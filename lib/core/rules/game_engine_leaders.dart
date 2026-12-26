part of 'game_engine.dart';

/// Leader abilities.
///
/// Kept as an extension so [GameEngine] can stay the single entry point while
/// the (large) set of leader implementations lives in its own file.
extension _LeaderAbilities on _AbilityResolver {
  void resolveLeader(
    PlayerState player,
    String ability, {
    CardRow? targetRow,
    CardInstance? target,
    List<CardInstance>? discard,
    CardInstance? deckPick,
  }) {
    switch (ability) {
      case 'foltest_king':
        _playWeatherFromDeck(player, Ability.fog);
      case 'foltest_lord':
        clearWeatherCards();
        engine._emit(const WeatherChanged({}));
      case 'foltest_siegemaster':
        _leaderHorn(player, CardRow.siege);
      case 'foltest_steelforged':
        _resolveRowScorch(player, CardRow.siege);
      case 'foltest_son':
        _resolveRowScorch(player, CardRow.ranged);
      case 'emhyr_imperial':
        _playWeatherFromDeck(player, Ability.rain);
      case 'emhyr_emperor':
        final hand = List.of(
          state.players[state.opponentOf(player.index)].hand,
        );
        random.shuffle(hand);
        engine._emit(
          AbilityTriggered(
            player: player.index,
            ability: ability,
            cards: hand.take(3).toList(),
          ),
        );
      case 'emhyr_relentless':
        _drawFromOpponentGrave(player, target: target);
      case 'eredin_commander':
        _leaderHorn(player, CardRow.close);
      case 'eredin_bringer_of_death':
        _restoreFromGraveToHand(player, target: target);
      case 'eredin_destroyer':
        _eredinDestroyer(player, discard: discard, deckPick: deckPick);
      case 'eredin_king':
        _playWeatherFromDeck(player, null, pick: deckPick);
      case 'francesca_queen':
        _resolveRowScorch(player, CardRow.close);
      case 'francesca_beautiful':
        _leaderHorn(player, CardRow.ranged);
      case 'francesca_pureblood':
        _playWeatherFromDeck(player, Ability.frost);
      case 'francesca_hope':
        _resolveFrancescaHope(player);
      case 'crach_an_craite':
        _shuffleGravesIntoDecks(player);
      default:
        break;
    }
  }

  /// Plays a weather card from the deck: the one whose only effect is
  /// [weatherAbility] (a Storm is not a Fog), or any of them when it is null.
  void _playWeatherFromDeck(
    PlayerState player,
    String? weatherAbility, {
    CardInstance? pick,
  }) {
    final candidates = player.deck
        .where(
          (c) => weatherAbility == null
              ? c.isWeather
              : c.abilities.length == 1 && c.hasAbility(weatherAbility),
        )
        .toList();
    if (candidates.isEmpty) return;
    _placeWeather(candidates.contains(pick) ? pick! : candidates.first);
  }

  void _leaderHorn(PlayerState player, CardRow row) {
    final stateRow = state.rowState(player.index, row);
    if (stateRow.hasSpecial) return;
    stateRow.special = CardInstance(
      uid: engine.nextUid(),
      definition: CardRepository.byId('horn'),
      owner: player.index,
    )..temporary = true;
  }

  void _drawFromOpponentGrave(PlayerState player, {CardInstance? target}) {
    final grave = state.players[state.opponentOf(player.index)].graveyard;
    final units = grave.where((c) => c.isUnit).toList()
      ..sort((a, b) => b.baseStrength.compareTo(a.baseStrength));
    if (units.isEmpty) return;
    final card = target != null && units.contains(target)
        ? target
        : units.first;
    grave.remove(card);
    card.owner = player.index;
    player.hand.add(card);
    engine._emit(
      AbilityTriggered(
        player: player.index,
        ability: 'emhyr_relentless',
        cards: [card],
      ),
    );
  }

  void _restoreFromGraveToHand(PlayerState player, {CardInstance? target}) {
    final units = player.graveyard.where((c) => c.isUnit).toList()
      ..sort((a, b) => b.baseStrength.compareTo(a.baseStrength));
    if (units.isEmpty) return;
    final card = target != null && units.contains(target)
        ? target
        : units.first;
    player.graveyard.remove(card);
    player.hand.add(card);
    engine._emit(
      AbilityTriggered(
        player: player.index,
        ability: 'eredin_bringer_of_death',
        cards: [card],
      ),
    );
  }

  void _eredinDestroyer(
    PlayerState player, {
    List<CardInstance>? discard,
    CardInstance? deckPick,
  }) {
    // The cost is two cards whenever the hand has them: the player's choice
    // first, completed by the most disposable cards.
    final discarded = {
      ...?discard?.where(player.hand.contains),
      ...discardOrder(player),
      ...player.hand,
    }.take(2).toList();
    for (final card in discarded) {
      toGrave(card);
    }
    if (player.deck.isNotEmpty) {
      final pick = deckPick != null && player.deck.contains(deckPick)
          ? deckPick
          : player.deck.first;
      player.deck.remove(pick);
      player.hand.add(pick);
    }
    if (discarded.isNotEmpty) {
      engine._emit(
        AbilityTriggered(
          player: player.index,
          ability: 'eredin_destroyer',
          cards: discarded,
        ),
      );
    }
  }

  void _resolveFrancescaHope(PlayerState player) {
    final close = state.rowState(player.index, CardRow.close);
    final ranged = state.rowState(player.index, CardRow.ranged);
    for (final source in [close, ranged]) {
      final destination = source == close ? ranged : close;
      for (final card in List.of(source.cards)) {
        if (card.row != CardRow.agile) continue;
        final here = Scoring.cardStrength(state, source, card);
        final there = Scoring.cardStrength(state, destination, card);
        if (there > here) {
          source.cards.remove(card);
          insertSorted(destination, card);
        }
      }
    }
    engine._emit(
      AbilityTriggered(player: player.index, ability: 'francesca_hope'),
    );
  }

  void _shuffleGravesIntoDecks(PlayerState player) {
    for (final p in state.players) {
      for (final card in List.of(p.graveyard)) {
        p.graveyard.remove(card);
        p.deck.add(card);
      }
      random.shuffle(p.deck);
    }
    engine._emit(
      AbilityTriggered(player: player.index, ability: 'crach_an_craite'),
    );
  }
}
