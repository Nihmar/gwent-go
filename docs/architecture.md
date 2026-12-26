# Architecture

This document describes how Gwent Go is organised and records the decisions that
matter for the project's stated goals: maintainability, cross-platform support,
localization and future multiplayer.

## Layers

```
presentation (Flutter)     screens, widgets, theme, controllers
        │  reads state, dispatches actions
core/rules                 GameEngine, scoring, abilities, AI
core/models                cards, players, rows, match state
core/data                  card catalog, factions, decks, repository
```

The dependency direction is one way: `presentation → core`. The core never
imports Flutter, which is what makes the engine testable and reusable.

### core/models

Pure data. `CardDefinition` is immutable and shared; `CardInstance` carries the
mutable per-match state (owner, current strength, Monsters' `noRemove`). Cards
are identified by a stable, language-independent string id (the reference
artwork file name). Ability identifiers such as `medic` or `scorch_c` are
likewise language independent.

### core/rules

`GameEngine` is the authoritative state machine. It is **synchronous**: every
public action (`playCard`, `pass`, `activateLeader`) resolves a complete turn
and records `GameEvent`s that the UI drains with `takeEvents()`. Round
transitions, faction perks, weather, and card abilities are all resolved inside
the engine.

Strength computation lives in `Scoring` and is pure; `Scoring.refresh` writes the
displayed values back onto the state. This mirrors classic Gwent formulas:
weather clamps units to 1, Tight Bond multiplies by the number of same-named
bonded cards, Morale adds +1 per other Morale card, and Commander's Horn doubles
the row.

Card abilities are grouped in `game_engine_abilities.dart`, a `part` of the
engine so placement helpers keep access to engine-private state while both files
stay small and cohesive.

### core/ai

`AiEvaluator` measures the exact value of a card by temporarily mutating the
board (and always restoring it), then the three personalities in `ai_players.dart`
select differently:

- **Easy** — greedy, plays its strongest legal card, never passes or uses a
  leader while it can still act.
- **Normal** — weighs every option and samples one proportionally, using the
  reference heuristics.
- **Hard** — deterministic greedy play plus card-advantage aware passing and
  round-close detection.

Difficulty only changes decision-making; the rules are identical at every level.

### presentation

`GameController` bridges the engine to the widget tree. It owns the human's
interaction state (selected card, pending row/target choice) and drives the AI
with short delays so its moves are readable. Screens are responsive: the home
screen, board and deck editor each switch between a phone and a desktop layout
at a width breakpoint.

The board is composed entirely from widgets (`Row`, `Container`, `Stack`,
`Image`); only card artwork and icon sprites are raster assets.

## Persistence

The core depends on a tiny `KeyValueStore` interface only. The Flutter layer
provides `SharedPreferencesStore`; tests use `InMemoryKeyValueStore`.
`ProfileRepository` builds on it to store settings, per-faction decks,
aggregate statistics and the paused match.

A match is serialized by `GameEngine.toJson` / `GameEngine.fromJson`: card
instances are stored once in a flat registry (id plus per-instance flags) and
every zone references them by `uid`. Only card ids are persisted, so a catalog
change cannot desynchronise a snapshot; unknown ids make the snapshot invalid
and it is discarded on load. The RNG seed is stored and the deck order is
explicit, so a resumed match keeps drawing the same cards.

`GameScreen` persists the snapshot through `onPersist` (debounced after each
change, and immediately when the app is backgrounded or the match is paused).
`HomeScreen` shows **Continue match** while a snapshot exists; finishing a match
records the statistics and clears the snapshot.

## Deck building

`DeckValidator` (core) enforces the deck rules and returns language-independent
[DeckIssue] values that the UI localizes: at least 22 unit cards (heroes count),
at most 10 special cards and at most 40 cards in total, cards restricted to the
faction plus neutral/special/weather, and copy limits respected. The deck editor
and the home screen both refuse to start an invalid deck.

`Collection` models ownership. It defaults to owning every card up to its
`maxCopies`, and explicit entries can restrict that (and are persisted), so a
future progression system can hook in without changing the validator or the
editor. There is no way to acquire cards yet.

## Localization

All user-facing strings come from `lib/l10n/app_en.arb` through Flutter's
`gen-l10n`. Card *names* are proper nouns and are not localized; card and ability
*descriptions* are looked up by their language-independent ability id via the
`GwentLocalizations` extension. Adding a language means adding an ARB file and a
locale entry — no rules or UI code changes.

## Determinism

The engine mutates state through `GameEngine.apply` and serializable
`GameCommand`s, so an action log can be replayed. `GameRandom` is an in-core
xorshift128 generator seeded with SplitMix32 — `dart:math` is deliberately not
used, because a seeded `Random` is not guaranteed to replay the same sequence
across Dart versions or platforms. It always records its seed, which match
snapshots store alongside the per-seat mulligan progress. The engine emits
events rather than performing animations, so replaying an action log reproduces
the same state.

## Multiplayer

Multiplayer is implemented as hotseat play (two humans on one device) and a
**host-authoritative LAN mode** for two devices. The full design and phased plan
live in [`multiplayer.md`](multiplayer.md); the summary below is kept for
context.

The model is **host-authoritative**: the host owns the single `GameEngine`,
validates serializable commands and sends the guest a redacted projection, so
the guest never simulates. Lockstep was rejected for v1 (hidden information,
cross-platform RNG guarantees, cheating). The plan was split into phases:

1. **Engine as a command processor** — serializable `GameCommand`s with
   rejection reasons, a custom in-core PRNG instead of `dart:math`, removal of
   the privileged local human, per-seat mulligan and the Scoia'tael
   first-player choice. *(done)*
2. **Fog of war and versioning** — `encodeProjection`/`decodeProjection`,
   catalog, rules and protocol versioning. *(done)*
3. **Session layer** — a Flutter-free `MatchTransport` plus `HostSession` /
   `ClientSession` speaking JSON messages, tested with an in-memory loopback.
   *(done)*
4. **Hotseat** — two humans on one device. *(done)*
5. **Presentation integration** — a `MatchBackend` abstraction, the
   `TurnDriver` split and the LAN lobby flow. *(done)*
6. **LAN transport and discovery** — TCP transport plus UDP announcement and
   discovery, with a manual address fallback, behind `lib/platform/`. *(done)*
7. **Reconnection** — a returning guest is caught up with a fresh projection.
   *(done)*
8. **Future transports** — Wi-Fi Direct and Bluetooth, investigated in
   [`transports.md`](transports.md).

`GameController` drives single-player and hotseat matches through `EngineBackend`
and a guest through `SessionBackend`, so the widgets render both cases
unchanged.

## Known limitations / follow-ups

- **Rule choices for the human:** target selection is implemented for Decoy,
  Medic, Eredin's Destroyer of Worlds (discard two, then draw one), Eredin,
  King of the Wild Hunt (pick a weather card), Emhyr's Relentless and Eredin's
  Bringer of Death (pick from a discard pile). A Medic revived by another Medic
  picks its own target automatically.
- **LAN guest:** the guest never sees its deck, so for abilities that search it
  the host picks the card, and Emhyr's Emperor does not show it the revealed
  cards. Both need the projection to carry private choices.
- **King Bran** is described as "units only lose half their Strength in bad
  weather"; the reference implementation does not apply it, so this project
  implements the ceiled half as the intended behaviour.
- **Sound effects:** match events are mapped to cues and played by an
  asset-backed player behind `SoundPlayer`, and the sound setting is honoured
  live. The cue files are not recorded yet, so playback is silent until they are
  dropped into `assets/audio/` (see the README there). Music is not implemented.
- **No progression:** `Collection` can restrict ownership, but there is no way
  to acquire cards yet, so it defaults to owning every card up to its copy
  limit.
- **Display font:** the mockup uses *Cinzel*; the app currently uses the
  platform serif fallback to avoid shipping a font dependency. Bundling Cinzel
  is a small follow-up.
- **Assets:** card artwork is copied from the reference art into `assets/`. If
  the upstream art changes, the copied files must be refreshed manually.
