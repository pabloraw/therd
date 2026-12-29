import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:therd_protocol/protocol.dart';

import 'app_server.dart';
import 'claude_sessions.dart';
import 'compact_window.dart';
import 'config.dart';
import 'herdr_client.dart';
import 'hook_router.dart';
import 'hook_server.dart';
import 'images.dart';
import 'log.dart';
import 'notifier.dart';
import 'pending.dart';
import 'push_registry.dart';
import 'seen_sync.dart';
import 'session_store.dart';
import 'transcript_tailer.dart';
import 'uploads.dart';
import 'worktrees.dart';

/// Une todas las piezas: hooks, transcripts, herdr, store y WebSocket.
class Daemon {
  Daemon({
    required this.paths,
    required this.config,
    required this.appHost,
    this.lanHosts = const [],
    this.hookHost = '127.0.0.1',
    this.refreshInterval = const Duration(seconds: 10),
    this.gitTtl = const Duration(seconds: 30),
    ClaudeSessions? claudeSessions,
    Worktrees? worktrees,
  }) : claudeSessions = claudeSessions ?? ClaudeSessions(paths.sessionsDir),
       worktrees = worktrees ?? Worktrees();

  final TherdPaths paths;
  final TherdConfig config;
  final String appHost;

  /// IPs de la red local donde el WebSocket escucha además de [appHost].
  final List<String> lanHosts;
  final String hookHost;
  final Duration refreshInterval;

  /// Cuánto vale lo preguntado a git sobre una carpeta: sin esto habría un
  /// par de procesos por workspace en cada refresco.
  final Duration gitTtl;
  final ClaudeSessions claudeSessions;
  final Worktrees worktrees;

  late final SessionStore store = SessionStore(
    windowFor: CompactWindows(paths.settingsFile).windowFor,
  );
  late final TranscriptHub hub = TranscriptHub(store, images: images);
  late final PendingManager pendings = PendingManager(
    timeout: config.pendingTimeout,
  );
  late final HerdrClient herdr = HerdrClient(
    paths.herdrSocket,
    sessions: claudeSessions,
  );
  late final HookRouter router = HookRouter(
    store: store,
    hub: hub,
    pendings: pendings,
    projectsDir: paths.projectsDir,
    hasClients: () => appServer.clientCount > 0,
    terminal: herdr,
    onTurnEnd: (sid) => turns.onTurnEnd(sid),
  );
  late final HookServer hookServer = HookServer(
    token: config.token,
    handler: router,
    host: hookHost,
    port: config.hookPort,
  );
  late final AppServer appServer = AppServer(
    token: config.token,
    store: store,
    pendings: pendings,
    herdr: herdr,
    worktrees: worktrees,
    host: appHost,
    lanHosts: lanHosts,
    daemonId: config.id.isEmpty ? null : config.id,
    machine: Platform.localHostname,
    port: config.appPort,
    push: push,
    seen: seen,
    uploads: uploads,
    images: images,
  );

  late final ImageStore images = ImageStore(paths.imagesDir);

  late final Uploads uploads = Uploads(paths.uploadsDir);

  /// Lo leído en el móvil se marca también visto en el PC.
  late final SeenSync seen = SeenSync(store: store, io: herdr);

  /// Avisos push por ntfy cuando Claude espera y no hay app conectada.
  late final PendingNotifier notifier = PendingNotifier(
    events: pendings.events,
    client: config.ntfy == null ? null : NtfyClient(config.ntfy!),
    hasClients: () => appServer.clientCount > 0,
    sessionInfo: store.info,
    push: push,
    sender: pushSender,
  );

  /// Aviso de fin de turno si nadie ha visto la sesión.
  late final TurnNotifier turns = TurnNotifier(
    store: store,
    pendings: pendings,
    client: config.ntfy == null ? null : NtfyClient(config.ntfy!),
    hasClients: () => appServer.clientCount > 0,
    push: push,
    sender: pushSender,
  );

  /// Los avisos llevan el id del daemon: con varios ordenadores emparejados,
  /// la app sabe a cuál contestar.
  late final PushSender pushSender = PushSender(
    daemonId: config.id.isEmpty ? null : config.id,
  );

  /// Endpoints de UnifiedPush que registran las apps.
  late final PushRegistry push = PushRegistry(file: paths.pushFile);

  StreamSubscription<HerdrEvent>? _herdrSub;
  Timer? _refreshTimer;
  Timer? _changedTimer;
  final Map<String, ({DateTime at, Future<WorktreeInfo?> info})> _git = {};

  /// Panes cuya sesión faltó en el último refresco con Claude aún delante.
  Set<String> _unregistered = {};
  bool _herdrWarned = false;
  bool _stopped = false;

  Future<void> start() async {
    // Antes de leer los transcripts: lo que se borre y siga haciendo falta
    // se vuelve a escribir al leerlos.
    await images.prune();
    hub.start();
    seen.start();
    notifier; // engancha la suscripción a los pendientes
    turns.start();
    await hookServer.start();
    await appServer.start();
    unawaited(uploads.prune());

    await refreshAgents();
    _herdrSub = herdr.events.listen(_onHerdrEvent);
    herdr.startEvents();
    _refreshTimer = Timer.periodic(refreshInterval, (_) => refreshAgents());
  }

  Future<void> stop() async {
    _stopped = true;
    _refreshTimer?.cancel();
    _changedTimer?.cancel();
    await _herdrSub?.cancel();
    await herdr.stop();
    await seen.dispose();
    await hub.stop();
    await appServer.stop();
    await hookServer.stop();
    router.dispose();
    await notifier.dispose();
    await turns.dispose();
    pendings.dispose();
    await store.dispose();
  }

  // ------------------------------------------------------------- herdr

  void _onHerdrEvent(HerdrEvent e) {
    switch (e.event) {
      case 'status':
        final pane = e.paneId;
        final status = e.status;
        if (pane != null && status != null) _sinceList?[pane] = status;
        final sid = pane == null ? null : store.sessionIdForPane(pane);
        if (sid != null && status != null) {
          store.setStatus(sid, status);
          _herdrStatus(sid, status);
        }
        // Sin sesión en el pane, o sin agente ya en él: puede haber cambiado.
        if (sid == null || status == SessionStatus.unknown) _refreshSoon();
      case 'changed' || 'connected':
        _refreshSoon();
    }
  }

  /// Junta las ráfagas de avisos (el título cambia a menudo) en un refresco.
  void _refreshSoon() {
    if (_stopped || (_changedTimer?.isActive ?? false)) return;
    _changedTimer = Timer(const Duration(milliseconds: 200), refreshAgents);
  }

  void _herdrStatus(String sid, SessionStatus status) {
    final before = store.herdrStatusOf(sid);
    store.setHerdrStatus(sid, status);
    if (before != status) seen.onHerdrStatus(sid, status);
    // Sin `before` es la primera vez que se ve la sesión (p. ej. al arrancar
    // el daemon), y desde `unknown` no se sabe qué hacía: no es un fin de
    // turno que se haya visto ocurrir.
    if (before != null &&
        before != SessionStatus.unknown &&
        before != status &&
        status == SessionStatus.done) {
      turns.onTurnEnd(sid);
    }
  }

  /// Sincroniza las sesiones con las terminales de herdr-core y reconstruye su
  /// histórico.
  ///
  /// Nunca lanza: una respuesta inesperada de herdr se registra y se sigue.
  /// Si ya hay un refresco en curso no se solapa; se repite al terminar.
  Future<void> refreshAgents() async {
    if (_refreshing) {
      _refreshAgain = true;
      return;
    }
    _refreshing = true;
    try {
      do {
        _refreshAgain = false;
        try {
          await _refreshAgentsOnce();
        } catch (e, st) {
          Log.error('refreshAgents falló', e, st);
        }
      } while (_refreshAgain && !_stopped);
    } finally {
      _refreshing = false;
    }
  }

  bool _refreshing = false;
  bool _refreshAgain = false;

  /// Estados llegados por evento mientras se refresca: son más nuevos que los
  /// de la lista, que se aplica después de esperar.
  Map<String, SessionStatus>? _sinceList;

  Future<void> _refreshAgentsOnce() async {
    if (_stopped) return;
    final since = _sinceList = <String, SessionStatus>{};
    // Se apuntan antes de pedir la lista: una terminal que nazca mientras
    // tanto no saldría en ella y parecería muerta.
    final hookPanes = store.hookPanes;
    final List<HerdrAgent> agents;
    try {
      agents = await herdr.agentList();
      if (_herdrWarned) Log.info('herdr: conexión recuperada');
      _herdrWarned = false;
    } on HerdrException catch (e) {
      if (!_herdrWarned) {
        Log.warn('herdr no disponible: ${e.message}');
        _herdrWarned = true;
      }
      return;
    }

    // Nombre y orden de cada tab y de cada space, como en herdr-app. Null si
    // no responde: se conservan los que hubiera.
    List<HerdrSpace>? spaces;
    try {
      spaces = await herdr.spaceList();
    } on HerdrException {
      // Se reintenta en el siguiente refresco.
    }
    final tabs = {
      for (final s in spaces ?? const <HerdrSpace>[])
        for (final t in s.tabs) t.id: t,
    };

    final live = <String>{};
    final unregistered = <String>{};
    for (final a in agents) {
      if (!a.isClaude) {
        // El registro se lee mientras Claude lo reescribe: si falta una vez
        // con Claude delante, la sesión se conserva hasta el siguiente.
        final known = store.sessionIdForPane(a.paneId);
        if (a.agent == 'claude' &&
            known != null &&
            !_unregistered.contains(a.paneId)) {
          unregistered.add(a.paneId);
          live.add(known);
        }
        // Sesión que solo se conoce por sus hooks: su space sale de aquí.
        if (known != null) {
          final tab = tabs[a.tabId];
          store.upsertSession(
            known,
            workspaceId: a.workspaceId,
            tabId: a.tabId,
            tabLabel: tab?.label,
            tabNumber: tab?.number,
          );
        }
        continue;
      }
      final sid = a.sessionId!;
      // La misma sesión abierta en dos terminales: vale la primera.
      if (!live.add(sid)) continue;
      final tab = tabs[a.tabId];
      final status = since[a.paneId] ?? a.status;
      final displaced = store.upsertSession(
        sid,
        paneId: a.paneId,
        workspaceId: a.workspaceId,
        herdrTitle: a.title,
        cwd: a.cwd,
        status: status,
        fromHerdr: true,
        tabId: a.tabId,
        tabLabel: tab?.label,
        tabNumber: tab?.number,
      );
      for (final old in displaced) {
        _forget(old);
      }
      _herdrStatus(sid, status);
      if (!hub.isAttached(sid)) {
        final path = findTranscript(paths.projectsDir, sid, [
          a.cwd,
          a.foregroundCwd,
        ]);
        if (path != null) hub.attach(sid, path);
      }
      if (store.info(sid)?.branch == null) {
        unawaited(_fillBranch(sid, a.foregroundCwd ?? a.cwd));
      }
    }
    _sinceList = null;
    _unregistered = unregistered;
    store.pruneHerdrSessions(live).forEach(_forget);
    final panes = {for (final a in agents) a.paneId};
    hookPanes.forEach((sid, pane) {
      if (!panes.contains(pane)) store.dropPane(sid, pane);
    });

    if (spaces == null) return;
    try {
      await _refreshWorkspaces(spaces, agents);
    } catch (e, st) {
      Log.error('No se pudieron actualizar los workspaces', e, st);
    }
  }

  void _forget(String sid) {
    hub.detach(sid);
    pendings.cancelSession(sid);
  }

  /// Los spaces de herdr-app, más los que alguna terminal lleve en su etiqueta
  /// y el documento aún no tenga, con su repo, su rama y el checkout principal
  /// del que cuelgan.
  Future<void> _refreshWorkspaces(
    List<HerdrSpace> spaces,
    List<HerdrAgent> agents,
  ) async {
    final known = {for (final s in spaces) s.id};
    final all = [
      ...spaces,
      for (final id in {for (final a in agents) a.workspaceId})
        if (id.isNotEmpty && !known.contains(id)) HerdrSpace(id: id, number: 0),
    ];
    final found = await Future.wait([
      for (final s in all) _spaceCheckout(s, agents),
    ]);
    // Checkout principal → su primer space.
    final mains = <String, String>{};
    for (final (i, (_, info)) in found.indexed) {
      if (info != null && !info.isLinked) {
        mains.putIfAbsent(info.checkout, () => all[i].id);
      }
    }
    store.setWorkspaces([
      for (final (i, (dir, info)) in found.indexed)
        WorkspaceInfo(
          workspaceId: all[i].id,
          number: i + 1,
          label: all[i].name.isNotEmpty
              ? all[i].name
              : info?.repoName ?? (dir == null ? '' : p.basename(dir)),
          repoName: info?.repoName,
          branch: info?.branch,
          isLinkedWorktree: info?.isLinked ?? false,
          parentWorkspaceId: info != null && info.isLinked
              ? mains[info.mainCheckout]
              : null,
        ),
    ]);
    _git.removeWhere((_, e) => DateTime.now().difference(e.at) >= gitTtl);
  }

  /// Carpeta de trabajo de un space y su checkout. Manda el cwd vivo de su
  /// primera terminal: `folder` es donde nació, que puede ser otro repo.
  Future<(String?, WorktreeInfo?)> _spaceCheckout(
    HerdrSpace space,
    List<HerdrAgent> agents,
  ) async {
    final order = {for (final t in space.tabs) t.id: t.number};
    HerdrAgent? first;
    for (final a in agents) {
      if (a.workspaceId != space.id) continue;
      if (first == null ||
          (order[a.tabId] ?? order.length + 1) <
              (order[first.tabId] ?? order.length + 1)) {
        first = a;
      }
    }
    final dir = first?.foregroundCwd ?? first?.cwd ?? space.folder;
    return (dir, dir == null ? null : await _checkout(dir));
  }

  Future<WorktreeInfo?> _checkout(String dir) {
    final cached = _git[dir];
    final now = DateTime.now();
    if (cached != null && now.difference(cached.at) < gitTtl) {
      return cached.info;
    }
    final info = worktrees.info(dir);
    _git[dir] = (at: now, info: info);
    return info;
  }

  Future<void> _fillBranch(String sid, String? cwd) async {
    if (cwd == null || cwd.isEmpty) return;
    final branch = (await _checkout(cwd))?.branch;
    if (branch != null && !_stopped) store.updateMeta(sid, branch: branch);
  }
}
