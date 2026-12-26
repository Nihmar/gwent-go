import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gwent_go/app.dart';
import 'package:gwent_go/core/data/card_repository.dart';
import 'package:gwent_go/core/models/card.dart';
import 'package:gwent_go/core/models/game_state.dart';
import 'package:gwent_go/core/models/player.dart';
import 'package:gwent_go/core/persistence/key_value_store.dart';
import 'package:gwent_go/core/persistence/profile_repository.dart';
import 'package:gwent_go/core/rules/game_engine.dart';
import 'package:gwent_go/core/rules/game_random.dart';
import 'package:gwent_go/presentation/controllers/game_controller.dart';
import 'package:gwent_go/presentation/controllers/settings_controller.dart';
import 'package:gwent_go/presentation/screens/game_screen.dart';
import 'package:gwent_go/presentation/screens/home_screen.dart';
import 'package:gwent_go/presentation/screens/settings_screen.dart';
import 'package:gwent_go/presentation/widgets/game/game_hand.dart';
import 'package:gwent_go/presentation/widgets/game/game_overlays.dart';
import 'package:gwent_go/presentation/widgets/gwent_card.dart';
import 'package:gwent_go/presentation/widgets/selectors.dart';

void setSurface(WidgetTester tester, double width, double height) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = Size(width, height);
  addTearDown(tester.view.reset);
}

void main() {
  group('Home screen', () {
    testWidgets('phone layout shows the play action', (tester) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(const GwentApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      expect(find.text('GWENT'), findsWidgets);
      expect(find.text('Play'), findsWidgets);
      expect(find.text('Normal'), findsOneWidget);
    });

    testWidgets('phone layout keeps its controls above the actions', (
      tester,
    ) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(const GwentApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      // The action area must not cover or clip the selectors: the faction row
      // and the deck tile have to sit entirely above the primary button.
      final actionsTop = tester.getRect(find.text('Play')).top;
      expect(find.text('Deck collection'), findsOneWidget);
      expect(
        tester.getRect(find.text('Deck collection')).bottom,
        lessThan(actionsTop),
      );
      expect(
        tester.getRect(find.byType(FactionSelector)).bottom,
        lessThan(actionsTop),
      );
    });

    testWidgets('desktop layout shows the navigation rail', (tester) async {
      setSurface(tester, 1280, 800);
      await tester.pumpWidget(const GwentApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      expect(find.byType(NavigationRail), findsOneWidget);
      expect(find.text('New match'), findsOneWidget);
    });

    testWidgets('picking a faction on desktop keeps its edited deck', (
      tester,
    ) async {
      setSurface(tester, 1280, 900);
      final settings = SettingsController(
        ProfileRepository(InMemoryKeyValueStore()),
      );
      final edited = CardRepository.defaultDeckFor(
        CardFaction.monsters,
      )!.copyWith(name: 'My monsters');
      await settings.saveDeck(edited);
      await settings.setFaction(CardFaction.realms);
      await tester.pumpWidget(GwentApp(home: HomeScreen(settings: settings)));
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('My monsters'));
      await tester.tap(find.text('My monsters'));
      await tester.pumpAndSettle();

      expect(settings.settings.faction, CardFaction.monsters);
      expect(settings.deckFor(CardFaction.monsters).name, 'My monsters');
      settings.dispose();
    });

    testWidgets('resetting the statistics asks first', (tester) async {
      setSurface(tester, 412, 915);
      final settings = SettingsController(
        ProfileRepository(InMemoryKeyValueStore()),
      );
      await settings.recordMatch(winner: 0, humanIndex: 0);
      await tester.pumpWidget(
        GwentApp(home: SettingsScreen(settings: settings)),
      );
      await tester.tap(find.text('Reset statistics'));
      await tester.pumpAndSettle();
      expect(settings.stats.matches, 1);

      await tester.tap(find.text('Reset'));
      await tester.pumpAndSettle();
      expect(settings.stats.matches, 0);
      settings.dispose();
    });

    testWidgets('starting a match opens the mulligan board', (tester) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(const GwentApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Play').first);
      await tester.pumpAndSettle();

      expect(find.textContaining('redraw'), findsOneWidget);
      expect(find.text('Keep hand'), findsOneWidget);
    });

    testWidgets('deck collection opens the deck editor', (tester) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(const GwentApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Deck collection'));
      await tester.pumpAndSettle();

      expect(find.text('Deck editor'), findsOneWidget);
      expect(find.text('Start game'), findsOneWidget);
    });

    testWidgets('offers to continue a saved match', (tester) async {
      setSurface(tester, 412, 915);
      final decks = CardRepository.defaultDecks();
      final repository = ProfileRepository(InMemoryKeyValueStore());
      final engine = GameEngine(
        firstDeck: decks[0],
        secondDeck: decks[1],
        difficulty: Difficulty.normal,
        random: GameRandom(3),
      );
      engine.startMatch();
      engine.finishMulligan(0);
      engine.finishMulligan(1);
      await repository.saveMatch(engine.toJson());
      final controller = SettingsController(repository);

      await tester.pumpWidget(GwentApp(home: HomeScreen(settings: controller)));
      await tester.pumpAndSettle();

      expect(find.text('Continue match'), findsOneWidget);
      controller.dispose();
    });

    testWidgets('blocks starting an invalid deck', (tester) async {
      setSurface(tester, 412, 915);
      final store = InMemoryKeyValueStore({
        'collection.owned': '{"blue_stripes":0}',
      });
      final controller = SettingsController(ProfileRepository(store));

      await tester.pumpWidget(GwentApp(home: HomeScreen(settings: controller)));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Play').first);
      await tester.pumpAndSettle();
      expect(find.text('Deck not playable'), findsOneWidget);
      controller.dispose();
    });

    testWidgets('can start a match from the deck editor', (tester) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(const GwentApp(home: HomeScreen()));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Deck collection'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Start game'));
      await tester.pumpAndSettle();

      expect(find.text('Keep hand'), findsOneWidget);
      // Flush the debounced match autosave timer.
      await tester.pump(const Duration(seconds: 1));
    });
  });

  group('Game screen', () {
    final decks = CardRepository.defaultDecks();

    testWidgets('renders the mulligan on a phone footprint', (tester) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(
        GwentApp(
          home: GameScreen(
            humanDeck: decks[0],
            opponentDeck: decks[1],
            difficulty: Difficulty.normal,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('redraw'), findsOneWidget);
    });

    testWidgets('renders the desktop rails and preview panel', (tester) async {
      setSurface(tester, 1280, 800);
      await tester.pumpWidget(
        GwentApp(
          home: GameScreen(
            humanDeck: decks[0],
            opponentDeck: decks[1],
            difficulty: Difficulty.hard,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('CARD PREVIEW'), findsOneWidget);
    });

    testWidgets('phone flow lets the player select and play a card', (
      tester,
    ) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(
        GwentApp(
          home: GameScreen(
            humanDeck: decks[0],
            opponentDeck: decks[1],
            difficulty: Difficulty.easy,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Keep hand'));
      await tester.pumpAndSettle();
      // Let a possible AI opening turn resolve; then it is the human's turn.
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      final handCard = find
          .descendant(
            of: find.byType(GameHand),
            matching: find.byType(GwentCard),
          )
          .first;
      await tester.tap(handCard);
      await tester.pumpAndSettle();

      expect(find.text('Play card'), findsOneWidget);
      // The phone strip must also expose the leader control.
      expect(find.text('Ready'), findsWidgets);

      // Cancelling dismisses the sheet so another card can be selected.
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.text('Play card'), findsNothing);
    });

    testWidgets('a passive leader is not labelled as used', (tester) async {
      setSurface(tester, 412, 915);
      final controller = GameController(
        humanDeck: DeckDefinition(
          id: 'test_passive',
          name: 'Test passive',
          faction: CardFaction.monsters,
          leader: CardRepository.byId('eredin_the_treacherous'),
          cardCounts: const {'gryffin': 12, 'nekker': 2},
        ),
        opponentDeck: CardRepository.defaultDecks()[0],
        difficulty: Difficulty.normal,
        seed: 3,
      );
      controller.start();
      controller.confirmMulligan();

      await tester.pumpWidget(GwentApp(home: GameScreen(controller: controller)));
      await tester.pumpAndSettle();

      expect(find.text('Passive'), findsWidgets);
      expect(find.text('Used'), findsNothing);
      expect(find.text('Ready'), findsNothing);
    });

    testWidgets('leader multi-select asks for confirmation', (tester) async {
      setSurface(tester, 412, 915);
      final controller = GameController(
        humanDeck: DeckDefinition(
          id: 'test_leader',
          name: 'Test leader',
          faction: CardFaction.monsters,
          leader: CardRepository.byId('eredin_gold'),
          cardCounts: const {'gryffin': 12, 'nekker': 2},
        ),
        opponentDeck: CardRepository.defaultDecks()[1],
        difficulty: Difficulty.normal,
        seed: 3,
      );
      controller.start();
      controller.engine!.finishMulligan(0);
      controller.state.currentPlayer = 0;
      controller.activateLeader();
      final choice = controller.pendingChoice!;

      await tester.pumpWidget(
        GwentApp(
          home: Scaffold(
            body: Stack(
              children: [ChoiceOverlay(controller: controller, choice: choice)],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Discard 2 cards'), findsOneWidget);

      await tester.tap(find.byType(GwentCard).at(0));
      await tester.pump();
      await tester.tap(find.byType(GwentCard).at(1));
      await tester.pump();
      expect(find.text('Confirm (2/2)'), findsOneWidget);
      controller.dispose();
    });

    testWidgets('mulligan redraw count does not grow when picking cards', (
      tester,
    ) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(
        GwentApp(
          home: GameScreen(
            humanDeck: decks[0],
            opponentDeck: decks[1],
            difficulty: Difficulty.normal,
          ),
        ),
      );
      await tester.pumpAndSettle();

      const hint = 'Choose up to 2 cards to redraw';
      expect(find.text(hint), findsOneWidget);

      final overlayCards = find.descendant(
        of: find.byType(MulliganOverlay),
        matching: find.byType(GwentCard),
      );
      await tester.tap(overlayCards.first);
      await tester.pumpAndSettle();

      // Selecting a card must not increase the redraw budget shown.
      expect(find.text(hint), findsOneWidget);
    });

    testWidgets('long-pressing a hand card opens its detail', (tester) async {
      setSurface(tester, 412, 915);
      await tester.pumpWidget(
        GwentApp(
          home: GameScreen(
            humanDeck: decks[0],
            opponentDeck: decks[1],
            difficulty: Difficulty.easy,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Keep hand'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
      await tester.pumpAndSettle();

      final handCard = find
          .descendant(
            of: find.byType(GameHand),
            matching: find.byType(GwentCard),
          )
          .first;
      await tester.longPress(handCard);
      await tester.pumpAndSettle();

      expect(find.text('Close'), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
      expect(find.text('Close'), findsNothing);
    });

    testWidgets('finishing a match leaves the board for the menu', (
      tester,
    ) async {
      setSurface(tester, 412, 915);
      final controller = GameController(
        humanDeck: decks[0],
        opponentDeck: decks[1],
        difficulty: Difficulty.normal,
        seed: 3,
      );
      controller.start();
      controller.confirmMulligan();

      await tester.pumpWidget(
        GwentApp(
          home: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute(
                    builder: (_) => GameScreen(controller: controller),
                  ),
                ),
                child: const Text('launcher'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('launcher'));
      await tester.pumpAndSettle();

      // Force the human to win the match while the board is open.
      controller.engine!.state
        ..phase = GamePhase.gameOver
        ..matchWinner = 0;
      controller.selectCard(null);
      await tester.pumpAndSettle();

      expect(find.text('You win the match'), findsOneWidget);
      await tester.tap(find.text('Main menu'));
      await tester.pumpAndSettle();

      // Acknowledging the result must not leave a dead board behind.
      expect(find.text('launcher'), findsOneWidget);
      expect(find.byType(GameScreen), findsNothing);
    });
  });
}
