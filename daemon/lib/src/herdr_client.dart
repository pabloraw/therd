import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:therd_protocol/protocol.dart';

import 'claude_sessions.dart';
import 'log.dart';
import 'seen_sync.dart';

/// Error devuelto por herdr-core. [code] es su `error.data.kind` (`blocked`,
/// `not_found`, `finished`...), o `unavailable` si no responde.
class HerdrException implements Exception {
  HerdrException(this.code, this.message);
  final String code;
  final String message;

  bool get isBlocked => code == 'blocked';
  bool get isUnavailable => code == 'unavailable';

  @override
  String toString() => 'HerdrException($code): $message';
}

/// Terminal local y viva, con lo que therd sabe de su agente.
class HerdrAgent {
  const HerdrAgent({
    required this.paneId,
    required this.status,
    this.workspaceId = '',
    this.tabId,
    this.agent,
    this.sessionId,
    this.pid,
    this.cwd,
    this.foregroundCwd,
    this.title,
    this.turn = 0,
    this.seen = 0,
  });

  /// Dirección de la terminal (`t7`).
  final String paneId;

  /// Etiqueta `herdr.space` ('' si no está en ningún space).
  final String workspaceId;

  /// Etiqueta `herdr.tab`.
  final String? tabId;
  final String? agent;
  final SessionStatus status;

  /// Sale del registro de Claude Code: herdr-core no lo sabe.
  final String? sessionId;

  /// Pid de la sesión, o el del primer plano si no hay sesión.
  final int? pid;

  /// Carpeta de arranque de la terminal.
  final String? cwd;

  /// Carpeta del programa en primer plano.
  final String? foregroundCwd;
  final String? title;

  /// Turno actual y último turno visto (etiqueta `herdr.seen`).
  final int turn;
  final int seen;

  bool get isClaude => agent == 'claude' && (sessionId ?? '').isNotEmpty;
}

/// Tab de un space. [number] es su posición desde 1 y [label] su nombre, o el
/// número si no lo tiene.
class HerdrTab {
  const HerdrTab({
    required this.id,
    required this.workspaceId,
    required this.label,
    required this.number,
  });

  final String id;
  final String workspaceId;
  final String label;
  final int number;
}

/// Space del documento `herdr-app`.
class HerdrSpace {
  const HerdrSpace({
    required this.id,
    required this.number,
    this.name = '',
    this.folder,
    this.tabs = const [],
  });

  final String id;

  /// '' si no tiene nombre puesto.
  final String name;

  /// Carpeta de nacimiento, que puede no ser donde trabajan sus terminales.
  final String? folder;
  final int number;
  final List<HerdrTab> tabs;
}

/// Aviso del stream de eventos:
/// - `connected`: suscripción (re)establecida.
/// - `status`: cambió el estado derivado de [paneId].
/// - `changed`: algo más cambió y hay que refrescar la lista.
class HerdrEvent {
  const HerdrEvent(this.event, this.data);
  final String event;
  final Map<String, dynamic> data;

  String? get paneId => data['pane_id'] as String?;
  SessionStatus? get status =>
      data.containsKey('status') ? SessionStatus.parse(data['status']) : null;
}

/// Estado que ve la app a partir de la palabra del programa. herdr-core deja
/// `done` aunque ya se haya visto: lo visto es la etiqueta `herdr.seen`.
/// [turnPending]: llegó `done` pero aún no el turno que lo acompaña.
SessionStatus deriveStatus({
  String? state,
  required int turn,
  required int seen,
  bool turnPending = false,
}) => switch (state) {
  'working' => SessionStatus.working,
  'blocked' || 'error' => SessionStatus.blocked,
  'idle' => SessionStatus.idle,
  'done' =>
    turnPending || turn > seen ? SessionStatus.done : SessionStatus.idle,
  _ => SessionStatus.unknown,
};

/// Acceso al terminal de una sesión para contestar diálogos de Claude Code.
abstract interface class TerminalIo {
  /// Espera a que nadie esté tecleando en [pane]; no escribe nada. herdr-core
  /// retiene lo que se le mande mientras alguien teclea y luego lo aplica sin
  /// volver a mirar: se espera antes y después se lee la pantalla.
  Future<void> awaitQuiet(String pane);
  Future<String> readVisible(String pane);
  Future<void> sendKeys(String pane, List<String> keys);

  /// Pega [text] y pulsa Enter aunque haya un diálogo abierto.
  Future<void> submitText(String pane, String text);
}

const _seenLabel = 'herdr.seen';
const _spaceLabel = 'herdr.space';
const _tabLabel = 'herdr.tab';

int _int(Object? v) => v is num ? v.toInt() : 0;

int _seenOf(Object? labels) =>
    int.tryParse('${asMap(labels)[_seenLabel]}') ?? 0;

/// Lo último sabido de una terminal por el stream de eventos.
class _Term {
  _Term();

  factory _Term.fromJson(Map<String, dynamic> j) {
    final status = asMap(j['status']);
    return _Term()
      ..state = status['state'] as String?
      ..app = status['app'] as String?
      ..turn = _int(j['turn'])
      ..labels = asMap(j['labels'])
      ..title = j['title'] as String? ?? '';
  }

  String? state;
  String? app;
  int turn = 0;
  Map<String, dynamic> labels = const {};
  String title = '';
  bool turnPending = false;

  SessionStatus get status => deriveStatus(
    state: state,
    turn: turn,
    seen: _seenOf(labels),
    turnPending: turnPending,
  );
}

/// Cliente de herdr-core: JSON-RPC 2.0 por socket Unix, un mensaje por línea.
/// Los `paneId` son direcciones de terminal (`t7`); las de otras máquinas
/// (`maquina/t7`) se descartan, que las atiende su propio therd.
class HerdrClient implements TerminalIo, SeenIo {
  HerdrClient(
    this.socketPath, {
    this.sessions,
    this.requestTimeout = const Duration(seconds: 5),
    this.sendTimeout = const Duration(seconds: 75),
    this.maxBackoff = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 45),
    this.quietTimeout = const Duration(seconds: 15),
    this.dialogSendTimeout = const Duration(seconds: 8),
    String? shell,
  }) : shell = shell ?? Platform.environment['SHELL'] ?? '/bin/bash';

  final String socketPath;

  /// Registro de Claude Code; sin él no hay `sessionId`.
  final ClaudeSessions? sessions;
  final Duration requestTimeout;

  /// `terminal.send` espera a que la persona termine su borrador (hasta 60 s).
  final Duration sendTimeout;
  final Duration maxBackoff;

  /// Sin ninguna línea (hay latido cada 15 s) se reconecta.
  final Duration idleTimeout;

  /// Cuánto se espera a que la persona deje de teclear antes de rendirse.
  final Duration quietTimeout;

  /// Plazo para mandar texto a un diálogo. Al cerrar la conexión herdr-core
  /// cancela lo que aún no haya escrito (p. ej. si espera un borrador). Tiene
  /// que pasar de los ~5 s que tarda en responder una vez escrito.
  final Duration dialogSendTimeout;

  /// Shell en la que se arranca Claude.
  final String shell;

  /// Tiempo máximo para que Claude arranque y quede listo.
  static const agentStartTimeout = Duration(seconds: 60);

  int _nextId = 0;

  Future<Socket> _connect() async {
    final socket = await Socket.connect(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
    ).timeout(requestTimeout);
    // Los fallos de escritura llegan por aquí; la lectura ya los delata.
    socket.done.ignore();
    return socket;
  }

  static String _request(Object id, String method, Map<String, dynamic> p) =>
      '${jsonEncode({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': p})}\n';

  static HerdrException _error(Object? error) {
    final e = asMap(error);
    final kind = asMap(e['data'])['kind'];
    return HerdrException(
      kind is String ? kind : 'error',
      e['message'] as String? ?? 'error desconocido',
    );
  }

  /// Llama a un método y devuelve `result`. Lanza [HerdrException].
  /// [timeout] sustituye a [requestTimeout] para métodos lentos.
  Future<Map<String, dynamic>> call(
    String method, [
    Map<String, dynamic> params = const {},
    Duration? timeout,
  ]) async {
    final Socket socket;
    try {
      socket = await _connect();
    } catch (e) {
      throw HerdrException('unavailable', 'No se pudo abrir $socketPath: $e');
    }
    try {
      socket.write(_request('therd:${++_nextId}', method, params));
      final line = await socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .first
          .timeout(timeout ?? requestTimeout);
      final resp = asMap(jsonDecode(line));
      if (resp['error'] != null) throw _error(resp['error']);
      return asMap(resp['result']);
    } on StateError {
      throw HerdrException('unavailable', 'herdr cerró la conexión');
    } on TimeoutException {
      throw HerdrException('unavailable', 'herdr no respondió a tiempo');
    } on SocketException catch (e) {
      throw HerdrException('unavailable', '$e');
    } on FormatException catch (e) {
      throw HerdrException('unavailable', 'Respuesta ilegible: ${e.message}');
    } finally {
      socket.destroy();
    }
  }

  Duration _atLeast(Duration d) => requestTimeout > d ? requestTimeout : d;

  Future<Map<String, dynamic>> _get(String pane) =>
      call('terminal.get', {'terminal': pane});

  /// Terminales locales y vivas. `terminal.list` ya trae etiquetas, primer
  /// plano y turno (comprobado en hc 0.1.23).
  Future<List<HerdrAgent>> agentList() async {
    final list = (await call('terminal.list'))['terminals'];
    final registry = await sessions?.read() ?? const <int, ClaudeSession>{};
    final terminals = [
      if (list is List)
        for (final t in list.map(asMap))
          if (_isLocalLive(t)) t,
    ];
    // Un pid que está en primer plano en una terminal no vale para otra.
    final foreground = {
      for (final t in terminals) asMap(t['foreground'])['pid'],
    };
    return [for (final t in terminals) _agent(t, registry, foreground)];
  }

  static bool _isLocalLive(Map<String, dynamic> t) {
    final address = t['address'];
    return address is String &&
        address.isNotEmpty &&
        !address.contains('/') &&
        t['state'] == 'live';
  }

  HerdrAgent _agent(
    Map<String, dynamic> t,
    Map<int, ClaudeSession> registry,
    Set<Object?> foreground,
  ) {
    final address = t['address'] as String;
    final fg = asMap(t['foreground']);
    final fgPid = (fg['pid'] as num?)?.toInt();
    // Manda el proceso en primer plano; si no está registrado (un envoltorio
    // lidera el grupo), su HC_TERMINAL_ID.
    // Con `claude` delante no se busca otra: si la suya falta es que se está
    // reescribiendo, y otra con el mismo HC_TERMINAL_ID sería de un anidado.
    final session =
        registry[fgPid] ??
        (fg['name'] == 'claude'
            ? null
            : registry.values
                  .where(
                    (s) =>
                        s.terminalId == address && !foreground.contains(s.pid),
                  )
                  .firstOrNull);
    final status = asMap(t['status']);
    final app = status['app'] as String?;
    final labels = asMap(t['labels']);
    final turn = _int(t['turn']);
    final seen = _seenOf(labels);
    final known = _terms[address];
    final title = t['title'] as String?;
    return HerdrAgent(
      paneId: address,
      workspaceId: labels[_spaceLabel] as String? ?? '',
      tabId: labels[_tabLabel] as String?,
      agent: session != null || app == 'claude-code' ? 'claude' : app,
      status: deriveStatus(
        state: status['state'] as String?,
        turn: turn,
        seen: seen,
        turnPending: known != null && known.turnPending && turn <= known.turn,
      ),
      sessionId: session?.sessionId,
      pid: session?.pid ?? fgPid,
      cwd: t['cwd'] as String?,
      foregroundCwd: fg['cwd'] as String?,
      title: title == null || title.isEmpty ? null : title,
      turn: turn,
      seen: seen,
    );
  }

  /// Spaces y tabs del documento `herdr-app`. No tiene esquema publicado: lo
  /// que no se entienda se omite.
  Future<List<HerdrSpace>> spaceList() async {
    final r = await call('doc.get', {'name': 'herdr-app'});
    final spaces = asMap(r['value'])['spaces'];
    if (spaces is! List) return const [];
    final out = <HerdrSpace>[];
    for (final (i, raw) in spaces.indexed) {
      final s = asMap(raw);
      final id = s['id'];
      if (id is! String || id.isEmpty) continue;
      final tabs = <HerdrTab>[];
      final rawTabs = s['tabs'];
      if (rawTabs is List) {
        for (final (j, rawTab) in rawTabs.indexed) {
          final t = asMap(rawTab);
          final tabId = t['id'];
          if (tabId is! String || tabId.isEmpty) continue;
          final name = t['name'];
          tabs.add(
            HerdrTab(
              id: tabId,
              workspaceId: id,
              label: name is String && name.isNotEmpty ? name : '${j + 1}',
              number: j + 1,
            ),
          );
        }
      }
      final name = s['name'];
      final folder = s['folder'];
      out.add(
        HerdrSpace(
          id: id,
          number: i + 1,
          name: name is String ? name : '',
          folder: folder is String && folder.isNotEmpty ? folder : null,
          tabs: tabs,
        ),
      );
    }
    return out;
  }

  // ------------------------------------------------------------ escritura

  /// Antes de escribir se comprueba que en primer plano sigue Claude: en una
  /// shell, el texto se ejecutaría como una orden.
  Future<void> _ensureClaude(String pane) async {
    if (!pane.contains('/') && await _claudeInFront(await _get(pane))) return;
    throw HerdrException(
      'not_claude',
      'Claude Code ya no está en primer plano en $pane',
    );
  }

  Future<bool> _claudeInFront(Map<String, dynamic> t) async {
    final fg = asMap(t['foreground']);
    final pid = (fg['pid'] as num?)?.toInt();
    // `claude -p` no lee el terminal: el texto acabaría en la shell.
    if (t['state'] != 'live' || pid == null || await _isPrint(fg, pid)) {
      return false;
    }
    if (asMap(t['status'])['app'] == 'claude-code' && fg['name'] == 'claude') {
      return true;
    }
    return (await sessions?.read())?.containsKey(pid) ?? false;
  }

  Future<bool> _isPrint(Map<String, dynamic> fg, int pid) async {
    final argv = fg['argv'];
    if (argv is List && (argv.contains('-p') || argv.contains('--print'))) {
      return true;
    }
    return await sessions?.isHeadless(pid) ?? false;
  }

  /// Escribe y envía un prompt. Lanza [HerdrException] (`blocked` si hay un
  /// diálogo abierto).
  Future<void> prompt(String pane, String text) async {
    await _ensureClaude(pane);
    await call('terminal.send', {'terminal': pane, 'text': text}, sendTimeout);
  }

  @override
  Future<void> submitText(String pane, String text) async {
    await _ensureClaude(pane);
    await call('terminal.send', {
      'terminal': pane,
      'text': text,
      'force': true,
    }, dialogSendTimeout);
  }

  /// Sin teclas no escribe nada, pero responde solo tras ~3 s sin que nadie
  /// teclee.
  @override
  Future<void> awaitQuiet(String pane) async {
    await call('terminal.keys', {
      'terminal': pane,
      'keys': const <String>[],
    }, quietTimeout);
  }

  @override
  Future<void> sendKeys(String pane, List<String> keys) async {
    await _ensureClaude(pane);
    // herdr-core espera unos segundos si alguien está tecleando.
    await call('terminal.keys', {
      'terminal': pane,
      'keys': keys,
    }, _atLeast(const Duration(seconds: 15)));
  }

  /// Lo que se ve ahora mismo en la terminal, sin códigos ANSI.
  @override
  Future<String> readVisible(String pane) async {
    final r = await call('terminal.read', {'terminal': pane, 'lines': 0});
    return r['text'] as String? ?? '';
  }

  @override
  Future<void> markSeen(String pane) async {
    final t = await _get(pane);
    final turn = _int(t['turn']);
    if (asMap(t['status'])['state'] != 'done' || turn <= _seenOf(t['labels'])) {
      return;
    }
    await call('terminal.label', {
      'terminal': pane,
      'labels': {_seenLabel: '$turn'},
    });
  }

  // ------------------------------------------------------- abrir y cerrar

  static String _randomHex() {
    final r = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        r.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  static String newSpaceId() => 'sp${_randomHex()}';

  /// Terminal nueva con Claude, en una tab nueva de [workspaceId] y sin robar
  /// el foco. Al salir Claude queda la shell. Devuelve su paneId.
  Future<String> runClaude({
    required String cwd,
    required String workspaceId,
  }) async {
    final r = await call('terminal.run', {
      'argv': [shell, '-ic', 'claude; exec $shell -i'],
      'cwd': cwd,
      'no_parent': true,
      'keep': true,
      'labels': {
        _spaceLabel: workspaceId.isEmpty ? newSpaceId() : workspaceId,
        _tabLabel: 'tb${_randomHex()}',
      },
    }, _atLeast(const Duration(seconds: 30)));
    final address = r['address'];
    if (address is! String || address.isEmpty) {
      throw HerdrException('bad_response', 'terminal.run sin dirección');
    }
    return address;
  }

  /// Espera a que Claude quede listo para recibir texto. Si se queda en un
  /// diálogo (p. ej. «trust this folder») lanza `blocked`.
  Future<void> waitReady(
    String pane, {
    Duration timeout = agentStartTimeout,
    Duration poll = const Duration(milliseconds: 300),
  }) async {
    final end = DateTime.now().add(timeout);
    while (true) {
      final t = await _get(pane);
      if (t['state'] != 'live') {
        throw HerdrException('finished', 'La terminal $pane terminó');
      }
      final status = asMap(t['status']);
      switch (status['state']) {
        case 'idle' || 'done':
          // Al arrancar, el core da `idle` unos 100 ms antes de ver a Claude
          // en primer plano, y hasta entonces no se le puede escribir.
          if (await _claudeInFront(t)) return;
        case 'blocked':
          throw HerdrException(
            'blocked',
            status['msg'] as String? ?? 'Claude Code espera una respuesta',
          );
      }
      if (DateTime.now().isAfter(end)) {
        throw HerdrException('unavailable', 'Claude Code no arrancó a tiempo');
      }
      await Future<void>.delayed(poll);
    }
  }

  /// Cierra la terminal (y lo que corre en ella).
  Future<void> paneClose(String pane) async {
    await call('terminal.kill', {
      'terminal': pane,
    }, _atLeast(const Duration(seconds: 15)));
  }

  // ------------------------------------------------------------ eventos

  final StreamController<HerdrEvent> _events = StreamController.broadcast();
  Stream<HerdrEvent> get events => _events.stream;

  final Map<String, _Term> _terms = {};
  bool _running = false;
  Socket? _eventSocket;
  bool _eventsUp = false;
  Completer<void>? _wake;

  /// ¿Está viva la suscripción de eventos?
  bool get eventsConnected => _eventsUp;

  /// Arranca el bucle de suscripción con reconexión y backoff.
  void startEvents() {
    if (_running) return;
    _running = true;
    unawaited(_loop());
  }

  Future<void> stop() async {
    _running = false;
    _eventsUp = false;
    _eventSocket?.destroy();
    if (_wake?.isCompleted == false) _wake!.complete();
  }

  Future<void> _loop() async {
    var delay = const Duration(seconds: 1);
    var loggedDown = false;
    // Tras un `missed` hay que refrescar además de reconectar.
    var missed = false;
    while (_running) {
      var resync = false;
      try {
        final socket = await _connect();
        _eventSocket = socket;
        if (!_running) {
          socket.destroy();
          break;
        }
        socket.write(_request('therd:sub', 'events.subscribe', const {}));
        var seq = -1;
        await for (final line
            in socket
                .cast<List<int>>()
                .transform(utf8.decoder)
                .transform(const LineSplitter())
                .timeout(idleTimeout)) {
          if (!_running) break;
          Map<String, dynamic> m;
          try {
            m = asMap(jsonDecode(line));
          } catch (_) {
            continue;
          }
          if (m['error'] != null) throw _error(m['error']);
          final params = asMap(m['params']);
          final method = m['method'];
          if (m.containsKey('result')) {
            final result = asMap(m['result']);
            seq = _int(result['seq']);
            delay = const Duration(seconds: 1);
            if (loggedDown) Log.info('herdr: eventos reconectados');
            loggedDown = false;
            _eventsUp = true;
            final changes = _snapshot(result['terminals']);
            _events.add(const HerdrEvent('connected', {}));
            changes.forEach(_events.add);
            if (missed) _changed();
            missed = false;
          } else if (method == 'missed' || params['type'] == 'missed') {
            if (params['terminals'] is List) {
              seq = _int(params['seq']);
              _snapshot(params['terminals']).forEach(_events.add);
              _changed();
            } else {
              // La suscripción nueva trae el snapshot al día.
              missed = resync = true;
              break;
            }
          } else if (method == 'event') {
            if (_int(params['seq']) <= seq) continue;
            seq = _int(params['seq']);
            _apply(params);
          }
        }
        socket.destroy();
      } catch (e) {
        _eventSocket?.destroy();
        if (!loggedDown && _running) {
          Log.warn('herdr: eventos no disponibles ($e), reintentando');
          loggedDown = true;
        }
      }
      _eventsUp = false;
      if (!_running) break;
      if (resync) continue;
      final wake = _wake = Completer<void>();
      final timer = Timer(delay, () {
        if (!wake.isCompleted) wake.complete();
      });
      await wake.future;
      timer.cancel();
      delay = delay * 2 > maxBackoff ? maxBackoff : delay * 2;
    }
  }

  void _changed([String? pane, String? type]) =>
      _events.add(HerdrEvent('changed', {'pane_id': ?pane, 'type': ?type}));

  static HerdrEvent _statusEvent(String pane, SessionStatus status) =>
      HerdrEvent('status', {'pane_id': pane, 'status': status.name});

  /// Rehace lo sabido desde un snapshot y devuelve los cambios de estado de
  /// las terminales que ya se conocían.
  List<HerdrEvent> _snapshot(Object? terminals) {
    final before = Map.of(_terms);
    _terms.clear();
    final out = <HerdrEvent>[];
    if (terminals is! List) return out;
    for (final t in terminals.map(asMap)) {
      if (!_isLocalLive(t)) continue;
      final address = t['address'] as String;
      final term = _terms[address] = _Term.fromJson(t);
      final old = before[address];
      if (old != null && old.status != term.status) {
        out.add(_statusEvent(address, term.status));
      }
    }
    return out;
  }

  void _apply(Map<String, dynamic> params) {
    final type = params['type'];
    final data = asMap(params['data']);
    if (type == 'doc') {
      if (data['name'] == 'herdr-app') _changed(null, 'doc');
      return;
    }
    final pane = params['terminal'];
    if (pane is! String || pane.contains('/')) return;

    switch (type) {
      case 'created' || 'restarted':
        if (data['address'] != null) _terms[pane] = _Term.fromJson(data);
        _changed(pane, '$type');
        return;
      case 'lost' || 'finished' || 'removed':
        _terms.remove(pane);
        _changed(pane, '$type');
        return;
      case 'status' || 'turn' || 'labels' || 'title':
        break;
      default:
        return;
    }

    final t = _terms.putIfAbsent(pane, _Term.new);
    final before = t.status;
    var refresh = false;
    switch (type) {
      case 'status':
        final status = asMap(data['status']);
        final state = status['state'] as String?;
        // `status` llega antes que `turn`: sin esto, un turno recién acabado
        // parecería ya visto.
        if (state != 'done') {
          t.turnPending = false;
        } else if (t.state == 'working') {
          t.turnPending = true;
        }
        t.state = state;
        refresh = t.app != status['app'];
        t.app = status['app'] as String?;
      case 'turn':
        t.turn = _int(data['turn']);
        t.state = data['state'] as String? ?? t.state;
        t.turnPending = false;
      case 'labels':
        final labels = asMap(data['labels']);
        final keys = {...t.labels.keys, ...labels.keys}..remove(_seenLabel);
        refresh = keys.any((k) => t.labels[k] != labels[k]);
        t.labels = labels;
        if (_seenOf(labels) > t.turn) t.turnPending = false;
      case 'title':
        final title = data['title'] as String? ?? '';
        refresh = title != t.title;
        t.title = title;
    }
    if (t.status != before) _events.add(_statusEvent(pane, t.status));
    if (refresh) _changed(pane, '$type');
  }
}
