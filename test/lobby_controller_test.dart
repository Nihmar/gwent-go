import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:gwent_go/core/data/card_repository.dart';
import 'package:gwent_go/core/models/game_state.dart';
import 'package:gwent_go/core/session/client_session.dart';
import 'package:gwent_go/presentation/controllers/game_controller.dart';
import 'package:gwent_go/presentation/controllers/lobby_controller.dart';
import 'package:gwent_go/platform/tcp_match_transport.dart';

/// A port that was free a moment ago.
Future<int> freeTcpPort() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return port;
}

Future<int> freeUdpPort() async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  socket.close();
  return port;
}

Future<void> until(bool Function() condition, {int tries = 100}) async {
  for (var i = 0; i < tries; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('condition not met in time');
}

void main() {
  final decks = CardRepository.defaultDecks();

  test('hosting advertises and becomes ready when a guest connects', () async {
    final port = await freeTcpPort();
    final lobby = LobbyController(
      name: 'Host',
      matchPort: port,
      discoveryPort: await freeUdpPort(),
      connectTimeout: const Duration(seconds: 5),
    );
    final hosting = lobby.hostMatch(decks[0]);
    await until(() => lobby.status == LobbyStatus.waitingForGuest);
    expect(lobby.isReady, isFalse);

    final guestSide = await TcpMatchTransport.connect('127.0.0.1', port: port);
    final guest = ClientSession(transport: guestSide, deck: decks[1]);
    guest.connect();
    await hosting;

    expect(lobby.status, LobbyStatus.ready);
    expect(lobby.hostSession, isNotNull);

    await lobby.cancel();
    expect(lobby.status, LobbyStatus.idle);
    await guest.close();
    lobby.dispose();
  });

  test('a guest browses, joins and gets its seat', () async {
    final port = await freeTcpPort();
    final discovery = await freeUdpPort();
    final hostLobby = LobbyController(
      name: 'Host',
      matchPort: port,
      discoveryPort: discovery,
      discoveryTarget: '127.0.0.1',
    );
    final guestLobby = LobbyController(
      name: 'Guest',
      matchPort: port,
      discoveryPort: discovery,
      discoveryTarget: '127.0.0.1',
    );

    final hosting = hostLobby.hostMatch(decks[0]);
    await guestLobby.browse();
    await until(() => guestLobby.hosts.isNotEmpty);
    expect(guestLobby.hosts.first.name, 'Host');
    await guestLobby.joinMatch(guestLobby.hosts.first, decks[1]);
    await hosting;

    expect(guestLobby.status, LobbyStatus.ready);
    expect(guestLobby.clientSession!.seat, 1);
    // The lobby must not report ready before the host's first projection, or
    // the game controller would be built without a state to render.
    expect(guestLobby.clientSession!.view, isNotNull);
    expect(hostLobby.status, LobbyStatus.ready);

    // The controller the lobby hands to the board must be buildable as-is.
    final controller = GameController.remote(
      session: guestLobby.clientSession!,
      localSeat: 1,
    );
    expect(controller.state.players, hasLength(2));
    controller.dispose();

    await guestLobby.cancel();
    await hostLobby.cancel();
    guestLobby.dispose();
    hostLobby.dispose();
  });

  test('hosting waits until it is cancelled and frees the port', () async {
    final port = await freeTcpPort();
    final lobby = LobbyController(
      name: 'Host',
      matchPort: port,
      discoveryPort: await freeUdpPort(),
      connectTimeout: const Duration(milliseconds: 20),
    );
    final hosting = lobby.hostMatch(decks[0]);
    // Well past the connection timeout: a guest may take its time.
    await Future<void>.delayed(const Duration(milliseconds: 150));
    expect(lobby.status, LobbyStatus.waitingForGuest);

    await lobby.cancel();
    await hosting;
    expect(lobby.status, LobbyStatus.idle);
    final reused = await TcpMatchTransport.listen(port: port);
    await reused.close();
    lobby.dispose();
  });

  test('a busy port and an absent host are reported', () async {
    final server = await TcpMatchTransport.listen(port: 0);
    final lobby = LobbyController(
      matchPort: server.port,
      discoveryPort: await freeUdpPort(),
    );
    await lobby.hostMatch(decks[0]);
    expect(lobby.status, LobbyStatus.failed);
    expect(lobby.failure, 'network');

    await server.close();
    await lobby.joinAddress('127.0.0.1', decks[1]);
    expect(lobby.status, LobbyStatus.failed);
    expect(lobby.failure, 'network');
    lobby.dispose();
  });

  test('a stray connection does not take the guest seat', () async {
    final port = await freeTcpPort();
    final lobby = LobbyController(
      matchPort: port,
      discoveryPort: await freeUdpPort(),
      discoveryTarget: '127.0.0.1',
    );
    unawaited(lobby.hostMatch(decks[0]));
    late Socket stray;
    await until(() => lobby.addresses.isNotEmpty || lobby.role != LobbyRole.idle);
    for (var i = 0; ; i++) {
      try {
        stray = await Socket.connect('127.0.0.1', port);
        break;
      } on SocketException {
        if (i > 50) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
    stray.write('GET / HTTP/1.1\n\n');
    await stray.drain<void>();
    stray.destroy();

    final guest = LobbyController(matchPort: port);
    // The host drops the stray session asynchronously.
    await until(() => lobby.hostSession == null);
    await guest.joinAddress('127.0.0.1', decks[1]);
    expect(guest.status, LobbyStatus.ready);
    await until(() => lobby.isReady);
    guest.dispose();
    lobby.dispose();
  });

  test('a LAN match is playable and survives a dropped link', () async {
    final port = await freeTcpPort();
    final hostLobby = LobbyController(
      matchPort: port,
      discoveryPort: await freeUdpPort(),
      discoveryTarget: '127.0.0.1',
    );
    final guestLobby = LobbyController(matchPort: port);
    final hosting = hostLobby.hostMatch(decks[0]);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await guestLobby.joinAddress('127.0.0.1', decks[1]);
    await hosting;

    final host = GameController.host(hostLobby.hostSession!);
    final guest = GameController.remote(
      session: guestLobby.clientSession!,
      localSeat: 1,
    );
    var hostUpdates = 0;
    host.addListener(() => hostUpdates++);

    // Each side sees the other's moves without doing anything itself.
    host.confirmMulligan();
    await until(() => guest.opponent.mulliganDone);
    hostUpdates = 0;
    guest.confirmMulligan();
    await until(() => host.state.phase == GamePhase.playing);
    await until(() => guest.state.phase == GamePhase.playing);
    expect(hostUpdates, greaterThan(0));

    // The link breaks without a goodbye on either side.
    await guestLobby.clientSession!.transport.close();
    await until(() => !host.opponentOnline && !guest.opponentOnline);

    expect(await guestLobby.reconnectGuest(), isTrue);
    await until(() => host.opponentOnline && guest.opponentOnline);

    final first = host.isLocalTurn ? host : guest;
    final second = identical(first, host) ? guest : host;
    first.pass();
    await until(() => second.isLocalTurn);
    second.pass();
    await until(() => host.state.roundNumber == 2);
    await until(() => guest.state.roundNumber == 2);

    host.dispose();
    guest.dispose();
    guestLobby.dispose();
    hostLobby.dispose();
  });
}
