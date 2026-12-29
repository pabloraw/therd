import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:therd_daemon/src/claude_sessions.dart';
import 'package:therd_daemon/src/herdr_client.dart';

/// Terminal falso: pantalla modificable y registro de lo que se pulsa.
class FakeTerminal implements TerminalIo {
  FakeTerminal([this.screen = '']);
  String screen;

  /// En orden: `List<String>` por cada tanda de teclas y `String` por cada
  /// texto enviado con Enter.
  final sent = <Object>[];

  /// Pantallas que salen, en orden, tras cada pulsación o envío (el diálogo
  /// siguiente de la cola de Claude Code).
  final List<String> nextScreens = [];

  /// Si no es null, las escrituras lo lanzan sin registrar nada.
  HerdrException? failWith;

  /// Lo que hace la persona mientras se la espera.
  void Function()? onQuiet;

  @override
  Future<void> awaitQuiet(String pane) async => onQuiet?.call();

  @override
  Future<String> readVisible(String pane) async => screen;

  @override
  Future<void> sendKeys(String pane, List<String> keys) async => _write(keys);

  @override
  Future<void> submitText(String pane, String text) async => _write(text);

  void _write(Object what) {
    if (failWith != null) throw failWith!;
    sent.add(what);
    if (nextScreens.isNotEmpty) screen = nextScreens.removeAt(0);
  }
}

/// Carpeta temporal bajo /tmp/claude-1000 (los sockets Unix piden rutas cortas).
Directory makeTemp(String prefix) {
  final base = Directory('/tmp/claude-1000/therd-test')
    ..createSync(recursive: true);
  return base.createTempSync(prefix);
}

/// Una terminal como la describe herdr-core. Por defecto, local, viva y con
/// Claude Code en primer plano. Con [status] null, sin estado (una shell).
Map<String, dynamic> terminalJson(
  String address, {
  String? status = 'idle',
  String app = 'claude-code',
  String? fgName,
  int? pid,
  int turn = 0,
  int? seen,
  String cwd = '/tmp/proyecto',
  String? foregroundCwd,
  String title = 'Claude Code',
  String? space = 'sp1',
  String? tab = 'tb1',
  String state = 'live',
}) => {
  'address': address,
  'argv': ['/usr/bin/zsh'],
  'cwd': cwd,
  'state': state,
  'title': title,
  'turn': turn,
  'keep': true,
  'labels': <String, dynamic>{
    'herdr.space': ?space,
    'herdr.tab': ?tab,
    if (seen != null) 'herdr.seen': '$seen',
  },
  'status': status == null ? null : {'app': app, 'state': status},
  'foreground': state != 'live'
      ? null
      : {
          'pid': pid ?? 1000 + (address.hashCode & 0xffff),
          'name': fgName ?? (status == null ? 'zsh' : 'claude'),
          'argv': <String>[],
          'cwd': foregroundCwd ?? cwd,
        },
};

/// Registro de sesiones de Claude Code y `/proc` de mentira.
class FakeClaude {
  FakeClaude(String root)
    : sessionsDir = '$root/sessions',
      procDir = '$root/proc' {
    Directory(sessionsDir).createSync(recursive: true);
    Directory(procDir).createSync(recursive: true);
  }

  final String sessionsDir;
  final String procDir;

  ClaudeSessions get sessions => ClaudeSessions(sessionsDir, procDir: procDir);

  /// Da de alta (o cambia, como hace `/clear`) la sesión del proceso [pid].
  void add(
    int pid,
    String sessionId, {
    String cwd = '/tmp/proyecto',
    String? terminal,
    String kind = 'interactive',
    String procStart = '777',
    String? runningStart,
    String entrypoint = 'cli',
  }) {
    File('$sessionsDir/$pid.json').writeAsStringSync(
      jsonEncode({
        'pid': pid,
        'sessionId': sessionId,
        'cwd': cwd,
        'procStart': procStart,
        'kind': kind,
        'entrypoint': entrypoint,
      }),
    );
    final dir = Directory('$procDir/$pid')..createSync();
    // Campo 22 = inicio del proceso; el nombre puede llevar espacios.
    final fields = List.filled(18, '0').join(' ');
    File('${dir.path}/stat').writeAsStringSync(
      '$pid (claude (x) y) S $fields ${runningStart ?? procStart} 0 0\n',
    );
    File('${dir.path}/environ').writeAsStringSync(
      [
        'HOME=/h',
        'SECRETO=no',
        if (terminal != null) 'HC_TERMINAL_ID=$terminal',
        '',
      ].join('\x00'),
    );
  }

  void remove(int pid) {
    File('$sessionsDir/$pid.json').deleteSync();
    Directory('$procDir/$pid').deleteSync(recursive: true);
  }
}

/// herdr-core falso por socket Unix (JSON-RPC 2.0, un mensaje por línea).
///
/// Contesta por sí solo a `terminal.*`, `doc.get` y `events.subscribe` con lo
/// que haya en [terminals], [screens] y [spaces]; [handlers] sustituye a
/// cualquier método.
class FakeHerdr {
  FakeHerdr(this.path);

  final String path;
  late ServerSocket _server;
  final List<Map<String, dynamic>> requests = [];
  final List<Socket> _subscribers = [];
  final List<Socket> _connections = [];

  /// Terminales por dirección (ver [terminalJson]).
  final Map<String, Map<String, dynamic>> terminals = {};

  /// Pantalla de cada terminal para `terminal.read`.
  final Map<String, String> screens = {};

  /// `value.spaces` del documento `herdr-app`.
  List<Map<String, dynamic>> spaces = [];

  /// Secuencia del último evento.
  int seq = 0;

  int _created = 0;

  /// Respuestas por método: `{result: ...}` o `{error: ...}` (ver [error]).
  final Map<String, Map<String, dynamic> Function(Map<String, dynamic> req)>
  handlers = {};

  static Map<String, dynamic> error(String kind, [String? message]) => {
    'error': {
      'code': -32000,
      'message': message ?? kind,
      'data': {'kind': kind, 'hint': ''},
    },
  };

  void add(Map<String, dynamic> terminal) =>
      terminals[terminal['address'] as String] = terminal;

  /// Peticiones recibidas, sin las de [method] si es null.
  List<String> get methods => [for (final r in requests) r['method'] as String];

  /// `params` de cada llamada a [method].
  List<Map<String, dynamic>> paramsOf(String method) => [
    for (final r in requests)
      if (r['method'] == method)
        Map<String, dynamic>.from(r['params'] as Map? ?? {}),
  ];

  Future<void> start() async {
    _server = await ServerSocket.bind(
      InternetAddress(path, type: InternetAddressType.unix),
      0,
    );
    _server.listen(_onConn);
  }

  void _onConn(Socket s) {
    _connections.add(s);
    s.done.ignore();
    s
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
          final req = Map<String, dynamic>.from(jsonDecode(line) as Map);
          requests.add(req);
          final method = req['method'] as String;
          final h = handlers[method];
          final body = h != null ? h(req) : _default(req);
          s.write(
            '${jsonEncode({'jsonrpc': '2.0', 'id': req['id'], ...body})}\n',
          );
          if (method == 'events.subscribe' && body['error'] == null) {
            _subscribers.add(s);
          }
        }, onError: (_) {});
  }

  Map<String, dynamic> _default(Map<String, dynamic> req) {
    final method = req['method'] as String;
    final p = Map<String, dynamic>.from(req['params'] as Map? ?? {});
    Map<String, dynamic> ok(Map<String, dynamic> r) => {'result': r};

    switch (method) {
      case 'terminal.list':
        return ok({
          'terminals': [
            for (final t in terminals.values)
              if (t['state'] == 'live') t,
          ],
          'hidden_finished': 0,
          'machines': <Object>[],
        });
      case 'events.subscribe':
        return ok({
          'channel': null,
          'seq': seq,
          'terminals': terminals.values.toList(),
        });
      case 'doc.get':
        return ok({
          'version': 1,
          'value': p['name'] == 'herdr-app' ? {'spaces': spaces} : null,
        });
      case 'terminal.run':
        final address = 'tn${++_created}';
        final labels = Map<String, dynamic>.from(p['labels'] as Map? ?? {});
        add(
          terminalJson(address, cwd: p['cwd'] as String? ?? '/')
            ..['labels'] = labels,
        );
        emit('created', address, terminals[address]!);
        return ok(terminals[address]!);
    }

    final address = p['terminal'] as String?;
    final t = terminals[address];
    if (address == null || t == null) {
      return method.startsWith('terminal.')
          ? error('not_found')
          : error('unknown_method', method);
    }
    switch (method) {
      case 'terminal.get':
        return ok(t);
      case 'terminal.read':
        return ok({
          'text': screens[address] ?? '',
          'complete': true,
          'how': 'screen',
        });
      case 'terminal.send' || 'terminal.keys':
        return ok({'turn': t['turn']});
      case 'terminal.label':
        final labels = Map<String, dynamic>.from(t['labels'] as Map)
          ..addAll(Map<String, dynamic>.from(p['labels'] as Map));
        t['labels'] = labels;
        emit('labels', address, {'labels': labels});
        return ok(t);
      case 'terminal.kill':
        finish(address);
        return ok(t);
    }
    return error('unknown_method', method);
  }

  void _push(Map<String, dynamic> message) {
    final line = '${jsonEncode({'jsonrpc': '2.0', ...message})}\n';
    for (final s in _subscribers) {
      s.write(line);
    }
  }

  /// Emite un evento a los suscriptores (no toca [terminals]).
  void emit(String type, String? terminal, Map<String, dynamic> data) => _push({
    'method': 'event',
    'params': {'seq': ++seq, 'terminal': terminal, 'type': type, 'data': data},
  });

  /// Cambia el estado de una terminal y emite `status`.
  void setStatus(
    String address,
    String? state, {
    String app = 'claude-code',
    String? kind,
    String? msg,
  }) {
    final status = state == null
        ? null
        : {'app': app, 'state': state, 'kind': ?kind, 'msg': ?msg};
    terminals[address]?['status'] = status;
    emit('status', address, {'status': status});
  }

  /// Cambia el turno de una terminal y emite `turn`.
  void setTurn(String address, int turn, String state) {
    terminals[address]?['turn'] = turn;
    emit('turn', address, {'state': state, 'turn': turn});
  }

  /// Fin de turno como lo manda herdr-core: primero `status` y luego `turn`.
  void endTurn(String address, {String state = 'done'}) {
    final turn = (terminals[address]?['turn'] as int? ?? 0) + 1;
    setStatus(address, state);
    setTurn(address, turn, state);
  }

  /// La terminal termina: queda como `finished` y se emite el evento.
  void finish(String address) {
    final t = terminals[address];
    if (t != null) {
      t['state'] = 'finished';
      t['status'] = null;
      t['foreground'] = null;
    }
    emit('finished', address, {'reason': 'killed', 'exit_code': null});
  }

  void heartbeat() => _push({
    'method': 'heartbeat',
    'params': {'seq': seq},
  });

  void missed() => _push({'method': 'missed', 'params': <String, dynamic>{}});

  int get subscriberCount => _subscribers.length;

  /// Corta las conexiones de eventos (simula caída de herdr).
  void dropSubscribers() {
    for (final s in _subscribers) {
      s.destroy();
    }
    _subscribers.clear();
  }

  Future<void> stop() async {
    dropSubscribers();
    for (final s in _connections) {
      s.destroy();
    }
    _connections.clear();
    await _server.close();
    try {
      File(path).deleteSync();
    } catch (_) {}
  }
}

/// Espera a que [cond] sea cierta (o falla por tiempo).
Future<void> waitFor(
  bool Function() cond, {
  Duration timeout = const Duration(seconds: 5),
  String what = 'condición',
}) async {
  final end = DateTime.now().add(timeout);
  while (!cond()) {
    if (DateTime.now().isAfter(end)) throw TimeoutException('Esperando $what');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
