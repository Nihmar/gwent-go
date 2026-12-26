import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../core/models/player.dart';
import '../../core/session/client_session.dart';
import '../../core/session/host_session.dart';
import '../../core/session/session_event.dart';
import '../../platform/lan_discovery.dart';
import '../../platform/tcp_match_transport.dart';

/// What this device is doing in the lobby.
enum LobbyRole { idle, hosting, joining }

/// Lifecycle of a lobby, surfaced by the UI.
enum LobbyStatus {
  /// Nothing started yet.
  idle,

  /// Hosting, announcing and waiting for a guest.
  waitingForGuest,

  /// Searching the LAN for hosts.
  browsing,

  /// Dialling a host.
  connecting,

  /// A transport is connected and the session is running.
  ready,

  /// Something failed; see [LobbyController.failure].
  failed,
}

/// Coordinates discovery, the TCP transport and the sessions for a LAN match.
///
/// The UI only starts [hostMatch] or [joinMatch] and reacts to [status]. All the
/// network details stay here, so the same coordinator can drive a different
/// [MatchTransport] later (for example Wi-Fi Direct).
class LobbyController extends ChangeNotifier {
  LobbyController({
    this.name = 'Host',
    this.matchPort = TcpMatchTransport.defaultPort,
    this.discoveryPort = LanAnnouncer.defaultPort,
    this.discoveryTarget = '255.255.255.255',
    this.connectTimeout = const Duration(seconds: 10),
  });

  final String name;
  final int matchPort;
  final int discoveryPort;

  /// Where announcements are sent; tests point it at loopback.
  final String discoveryTarget;

  final Duration connectTimeout;

  LobbyRole _role = LobbyRole.idle;
  LobbyStatus _status = LobbyStatus.idle;
  List<DiscoveredHost> _hosts = const [];
  String? _failure;

  ServerSocket? _server;
  LanAnnouncer? _announcer;
  LanBrowser? _browser;
  StreamSubscription<DiscoveredHost>? _browserSubscription;
  HostSession? _hostSession;
  ClientSession? _clientSession;

  /// Host last joined, so the guest can re-dial it after a disconnect.
  DiscoveredHost? _joinedHost;

  /// Address the current guest plays from, so only that device can take over a
  /// link the host still believes is alive.
  String? _guestAddress;

  /// Completes [hostMatch] once a guest is in or hosting stops.
  Completer<void>? _hosting;

  /// Bumped by every teardown, so an attempt that was cancelled while it was
  /// waiting on the network notices and gives up quietly.
  int _run = 0;
  bool _disposed = false;

  /// Addresses a guest can type in while this device is hosting.
  List<String> get addresses => _addresses;
  List<String> _addresses = const [];

  LobbyRole get role => _role;
  LobbyStatus get status => _status;
  List<DiscoveredHost> get hosts => _hosts;

  /// Why the lobby [LobbyStatus.failed]: a [SessionFailure] code, `timeout` or
  /// `network`.
  String? get failure => _failure;
  HostSession? get hostSession => _hostSession;
  ClientSession? get clientSession => _clientSession;

  /// True once a session can drive a game screen.
  bool get isReady => _status == LobbyStatus.ready;

  /// Re-dials the host this guest had joined and resumes the match.
  ///
  /// The host answers a returning guest with a fresh projection, so the client
  /// keeps its session and only swaps the link. Returns false when the host is
  /// still unreachable, leaving the match open for another attempt.
  Future<bool> reconnectGuest() async {
    final host = _joinedHost;
    final session = _clientSession;
    if (host == null || session == null || session.isClosed) return false;
    final run = _run;
    try {
      final transport = await _dial(host);
      if (run != _run) {
        await transport.close();
        return false;
      }
      await session.reconnect(transport);
      return true;
    } on Object {
      return false;
    }
  }

  Future<TcpMatchTransport> _dial(DiscoveredHost host) =>
      TcpMatchTransport.connect(
        host.address,
        port: host.matchPort,
        timeout: connectTimeout,
      );

  // ---------------------------------------------------------------------------
  // Hosting
  // ---------------------------------------------------------------------------

  /// Binds [matchPort], announces the match and waits for a guest.
  ///
  /// Completes when the guest's session is up, hosting is cancelled or the port
  /// cannot be bound. There is no deadline: the other player may take a while.
  Future<void> hostMatch(DeckDefinition deck) async {
    await _teardown();
    final run = _run;
    _role = LobbyRole.hosting;
    _setStatus(LobbyStatus.waitingForGuest);
    try {
      final server = await TcpMatchTransport.listen(port: matchPort);
      if (run != _run) {
        await server.close();
        return;
      }
      _server = server;
      final hosting = _hosting = Completer<void>();
      // The server outlives the first guest, so it can come back after a drop.
      server.listen((socket) => unawaited(_admit(socket, deck)));
      final announcer = _announcer = LanAnnouncer(
        name: name,
        matchPort: matchPort,
        port: discoveryPort,
        target: discoveryTarget,
      );
      await announcer.start();
      final addresses = await localHostAddresses();
      if (run == _run && !hosting.isCompleted) {
        _addresses = addresses;
        _notify();
      }
      await hosting.future;
    } on Object {
      if (run == _run) await _fail('network');
    }
  }

  /// Handles one incoming connection: the first valid guest starts the match,
  /// later ones only replace that guest's broken link.
  Future<void> _admit(Socket socket, DeckDefinition deck) async {
    final String address;
    final TcpMatchTransport link;
    try {
      address = socket.remoteAddress.address;
      link = TcpMatchTransport(socket);
    } on SocketException {
      socket.destroy();
      return;
    }
    final current = _hostSession;
    if (current != null) {
      final returning =
          current.isReady &&
          (!current.guestOnline || address == _guestAddress);
      if (!returning) return link.close();
      _guestAddress = address;
      return current.rebind(link);
    }

    final session = _hostSession = HostSession(
      transport: link,
      hostSeat: 0,
      hostDeck: deck,
      opponentName: 'Guest',
    );
    _guestAddress = address;
    var started = false;
    try {
      final outcome = await session.events
          .firstWhere((event) => event is! SessionReady)
          .timeout(connectTimeout);
      started = outcome is SessionStarted;
    } on Object {
      // Timed out, or the session was closed by a teardown.
    }
    if (!identical(_hostSession, session)) return;
    if (!started) {
      // Not a usable guest (wrong version, bad deck, port scan): keep waiting.
      _hostSession = null;
      return session.close();
    }
    await _announcer?.stop();
    _announcer = null;
    if (!identical(_hostSession, session)) return;
    _setStatus(LobbyStatus.ready);
    _hosting?.complete();
  }

  // ---------------------------------------------------------------------------
  // Joining
  // ---------------------------------------------------------------------------

  /// Watches the LAN for hosts until [cancel] or [joinMatch].
  Future<void> browse() async {
    await _teardown();
    final run = _run;
    _role = LobbyRole.joining;
    _setStatus(LobbyStatus.browsing);
    try {
      final browser = LanBrowser(port: discoveryPort);
      await browser.start();
      if (run != _run) return await browser.close();
      _browser = browser;
      _browserSubscription = browser.hosts.listen((host) {
        _hosts = [..._hosts.where((seen) => seen.id != host.id), host];
        _notify();
      });
    } on Object {
      if (run == _run) await _fail('network');
    }
  }

  /// Connects to [host] and completes the handshake.
  ///
  /// The lobby only reports [LobbyStatus.ready] once the host has sent its first
  /// projection: a guest renders the host's state, so handing it a session that
  /// has a seat but no view would crash the game screen immediately.
  Future<void> joinMatch(DiscoveredHost host, DeckDefinition deck) async {
    await _teardown();
    final run = _run;
    _role = LobbyRole.joining;
    _setStatus(LobbyStatus.connecting);
    try {
      final transport = await _dial(host);
      if (run != _run) return await transport.close();
      final session = ClientSession(transport: transport, deck: deck);
      _clientSession = session;
      _joinedHost = host;
      // Subscribe before connecting: the answer can arrive at any time. The
      // first view implies the seat, which the host assigns before it.
      final outcome = session.events
          .firstWhere(
            (event) => event is SessionViewUpdated || event is SessionFailed,
          )
          .timeout(connectTimeout);
      session.connect();
      final event = await outcome;
      if (run != _run) return;
      if (event is SessionFailed) return await _fail(event.code);
      _setStatus(LobbyStatus.ready);
    } on TimeoutException {
      if (run == _run) await _fail('timeout');
    } on Object {
      if (run == _run) await _fail('network');
    }
  }

  /// Connects to a manually entered address, for networks without discovery.
  Future<void> joinAddress(String address, DeckDefinition deck) => joinMatch(
    DiscoveredHost(
      id: 'manual',
      name: address,
      address: address,
      matchPort: matchPort,
    ),
    deck,
  );

  // ---------------------------------------------------------------------------
  // Teardown
  // ---------------------------------------------------------------------------

  /// Stops announcing, browsing and any session.
  Future<void> cancel() async {
    await _teardown();
    _setStatus(LobbyStatus.idle);
  }

  Future<void> _fail(String code) async {
    await _teardown();
    _failure = code;
    _setStatus(LobbyStatus.failed);
  }

  /// Releases every resource. The fields are cleared before anything is
  /// awaited, so whatever runs meanwhile already sees a clean lobby.
  Future<void> _teardown() async {
    _run++;
    final server = _server;
    final announcer = _announcer;
    final browser = _browser;
    final browserSubscription = _browserSubscription;
    final hostSession = _hostSession;
    final clientSession = _clientSession;
    final hosting = _hosting;
    _server = null;
    _announcer = null;
    _browser = null;
    _browserSubscription = null;
    _hostSession = null;
    _clientSession = null;
    _hosting = null;
    _joinedHost = null;
    _guestAddress = null;
    _role = LobbyRole.idle;
    _hosts = const [];
    _addresses = const [];
    _failure = null;
    if (hosting != null && !hosting.isCompleted) hosting.complete();
    await announcer?.stop();
    await browserSubscription?.cancel();
    await browser?.close();
    await server?.close();
    // The sessions own their transports.
    await hostSession?.close();
    await clientSession?.close();
  }

  void _setStatus(LobbyStatus status) {
    _status = status;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_teardown());
    super.dispose();
  }
}
