import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/app_server.dart';
import 'package:therd_daemon/src/herdr_client.dart';
import 'package:therd_daemon/src/images.dart';
import 'package:therd_daemon/src/pending.dart';
import 'package:therd_daemon/src/session_store.dart';
import 'package:therd_daemon/src/uploads.dart';
import 'package:therd_daemon/src/worktrees.dart';
import 'package:therd_protocol/protocol.dart';

import 'support.dart';

const token = 'secreto';

class Conn {
  Conn(this.ws) {
    ws.listen((d) => messages.add(decodeMessage(d as String)));
  }
  final WebSocket ws;
  final List<Message> messages = [];

  void send(ClientMessage m) => ws.add(m.encode());

  Future<T> next<T extends Message>({bool Function(T)? where}) async {
    var i = 0;
    final end = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(end)) {
      for (; i < messages.length; i++) {
        final m = messages[i];
        if (m is T && (where == null || where(m))) {
          messages.removeAt(i);
          return m;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw TimeoutException('mensaje $T');
  }
}

void main() {
  late Directory tmp;
  late FakeHerdr fake;
  late SessionStore store;
  late PendingManager pendings;
  late AppServer app;
  late HerdrClient herdr;

  setUp(() async {
    tmp = makeTemp('app');
    fake = FakeHerdr('${tmp.path}/h.sock');
    await fake.start();
    fake.add(terminalJson('t1'));
    herdr = HerdrClient(fake.path, requestTimeout: const Duration(seconds: 2));
    store = SessionStore();
    pendings = PendingManager(timeout: const Duration(seconds: 30));
    app = AppServer(
      token: token,
      store: store,
      pendings: pendings,
      herdr: herdr,
      port: 0,
      authTimeout: const Duration(milliseconds: 300),
      interruptDelay: const Duration(milliseconds: 10),
      closeTimeout: const Duration(milliseconds: 500),
      // Sin el HOME real: los worktrees de prueba van a la carpeta temporal.
      worktrees: Worktrees(
        env: {'HOME': tmp.path, 'PATH': Platform.environment['PATH']!},
      ),
      uploads: Uploads('${tmp.path}/therd/uploads'),
      images: ImageStore('${tmp.path}/images'),
    );
    await app.start();
    store.upsertSession(
      's1',
      paneId: 't1',
      cwd: '/tmp/p',
      herdrTitle: 'Tarea',
      fromHerdr: true,
    );
    for (var i = 1; i <= 5; i++) {
      store.ingest(
        's1',
        AssistantTextItem(
          id: 'i$i',
          sessionId: 's1',
          seq: 0,
          timestamp: DateTime.utc(2026),
          text: 't$i',
        ),
      );
    }
  });

  tearDown(() async {
    await app.stop();
    pendings.dispose();
    await herdr.stop();
    await fake.stop();
    tmp.deleteSync(recursive: true);
  });

  Future<Conn> connect({String query = '?token=$token'}) async =>
      Conn(await WebSocket.connect('ws://127.0.0.1:${app.port}/$query'));

  test('escucha también en la red local y lo anuncia en el hello', () async {
    // El de setUp ocupa 127.0.0.1; este usa 127.0.0.1 como Tailscale y
    // 127.0.0.2 como red local, con una IP inexistente que no debe tumbarlo.
    final lan = AppServer(
      token: token,
      store: store,
      pendings: pendings,
      herdr: herdr,
      port: 0,
      lanHosts: const ['127.0.0.2', '203.0.113.9'],
      daemonId: 'd1',
      machine: 'sobremesa',
    );
    await lan.start();
    addTearDown(lan.stop);
    expect(lan.lanBound, ['127.0.0.2']);
    final c = Conn(
      await WebSocket.connect('ws://127.0.0.2:${lan.port}/?token=$token'),
    );
    final hello = await c.next<HelloMessage>();
    expect(hello.lanHosts, ['127.0.0.2']);
    expect(hello.daemonId, 'd1');
    expect(hello.machine, 'sobremesa');
    await c.ws.close();
  });

  test('auth por query: primer mensaje es hello con las sesiones', () async {
    final c = await connect();
    final hello = await c.next<HelloMessage>();
    expect(hello.version, protocolVersion);
    expect(hello.version, 2);
    expect(hello.sessions.single.sessionId, 's1');
    expect(hello.sessions.single.title, 'Tarea');
    expect(hello.sessions.single.lastSeq, 5);
    expect(app.clientCount, 1);
  });

  test('auth por primer mensaje', () async {
    final c = await connect(query: '');
    c.send(const AuthMessage(token: token));
    await c.next<HelloMessage>();
  });

  test('token incorrecto: error unauthorized y cierre', () async {
    final c = await connect(query: '?token=mal');
    final e = await c.next<ErrorMessage>();
    expect(e.code, ErrorCode.unauthorized);
    final c2 = await connect(query: '');
    c2.send(const AuthMessage(token: 'mal'));
    expect((await c2.next<ErrorMessage>()).code, ErrorCode.unauthorized);
    expect(app.clientCount, 0);
  });

  test('un mensaje grande sin autenticar cierra con política', () async {
    final ws = await WebSocket.connect('ws://127.0.0.1:${app.port}/');
    final closed = ws.drain<void>();
    ws.add('x' * (70 << 10));
    await closed.timeout(const Duration(seconds: 5));
    expect(ws.closeCode, WebSocketStatus.policyViolation);
    expect(app.clientCount, 0);
  });

  test(
    'un mensaje por encima del tope autenticado cierra con política',
    () async {
      final small = AppServer(
        token: token,
        store: store,
        pendings: pendings,
        herdr: herdr,
        port: 0,
        maxMessageBytes: 1000,
      );
      await small.start();
      addTearDown(small.stop);
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${small.port}/?token=$token',
      );
      final closed = ws.drain<void>();
      ws.add('x' * 2000);
      await closed.timeout(const Duration(seconds: 5));
      expect(ws.closeCode, WebSocketStatus.policyViolation);
    },
  );

  test('sin auth a tiempo se cierra', () async {
    final c = await connect(query: '');
    expect((await c.next<ErrorMessage>()).code, ErrorCode.unauthorized);
  });

  test(
    'subscribe: backlog paginado, luego item.append y item.update en directo',
    () async {
      final c = await connect();
      await c.next<HelloMessage>();
      c.send(const SubscribeMessage(sessionId: 's1', limit: 2));
      var b = await c.next<BacklogMessage>();
      expect(b.items.map((i) => i.seq), [4, 5]);
      expect(b.cursor, 4);
      expect(b.hasMore, isTrue);
      c.send(SubscribeMessage(sessionId: 's1', before: b.cursor, limit: 2));
      b = await c.next<BacklogMessage>();
      expect(b.items.map((i) => i.seq), [2, 3]);

      store.ingest(
        's1',
        ToolCallItem(
          id: 't1',
          sessionId: 's1',
          seq: 0,
          timestamp: DateTime.utc(2026),
          toolName: 'Bash',
        ),
      );
      final ap = await c.next<ItemAppendMessage>();
      expect(ap.item.seq, 6);
      store.completeTool('s1', 't1', isError: false, result: 'ok');
      final up = await c.next<ItemUpdateMessage>();
      expect((up.item as ToolCallItem).status, ToolStatus.ok);

      c.send(const UnsubscribeMessage(sessionId: 's1'));
      c.send(const PingMessage());
      await c.next<PongMessage>();
      store.ingest(
        's1',
        AssistantTextItem(
          id: 'i9',
          sessionId: 's1',
          seq: 0,
          timestamp: DateTime.utc(2026),
          text: 'z',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.messages.whereType<ItemAppendMessage>(), isEmpty);
    },
  );

  test('sesión eliminada y recreada: la suscripción se descarta', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    c.send(const SubscribeMessage(sessionId: 's1'));
    await c.next<BacklogMessage>();
    store.removeSession('s1');
    store.upsertSession('s1', paneId: 't1', cwd: '/tmp/p', fromHerdr: true);
    c.send(const PingMessage());
    await c.next<PongMessage>();
    c.messages.clear();
    store.ingest(
      's1',
      AssistantTextItem(
        id: 'n1',
        sessionId: 's1',
        seq: 0,
        timestamp: DateTime.utc(2026),
        text: 'nuevo',
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(c.messages.whereType<ItemAppendMessage>(), isEmpty);
  });

  test('subscribe a sesión desconocida da error', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    c.send(const SubscribeMessage(sessionId: 'nope'));
    expect((await c.next<ErrorMessage>()).code, ErrorCode.unknownSession);
  });

  test('cambios de estado y de sesiones se envían a todos', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    store.setStatus('s1', SessionStatus.working);
    final st = await c.next<StatusMessage>();
    expect(st.status, SessionStatus.working);
    store.upsertSession('s2', cwd: '/tmp/q');
    final ss = await c.next<SessionsMessage>(
      where: (m) => m.sessions.length == 2,
    );
    expect(ss.sessions.map((s) => s.sessionId), containsAll(['s1', 's2']));
  });

  test('prompt: terminal.send sin force; blocked da error legible', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    c.send(const PromptMessage(sessionId: 's1', text: 'hola'));
    await waitFor(() => fake.methods.contains('terminal.send'), what: 'prompt');
    expect(fake.paramsOf('terminal.send').single, {
      'terminal': 't1',
      'text': 'hola',
    });

    fake.handlers['terminal.send'] = (_) => FakeHerdr.error('blocked');
    c.send(const PromptMessage(sessionId: 's1', text: 'otra'));
    final e = await c.next<ErrorMessage>();
    expect(e.code, ErrorCode.agentBlocked);
    expect(e.message, contains('terminal'));

    c.send(const PromptMessage(sessionId: 'nope', text: 'x'));
    expect((await c.next<ErrorMessage>()).code, ErrorCode.unknownSession);
  });

  test('prompt con Claude fuera de primer plano no escribe nada', () async {
    fake.add(terminalJson('t1', status: null));
    final c = await connect();
    await c.next<HelloMessage>();
    c.send(const PromptMessage(sessionId: 's1', text: 'rm -rf /'));
    final e = await c.next<ErrorMessage>();
    expect(e.code, ErrorCode.badRequest);
    expect(e.message, contains('primer plano'));
    expect(fake.methods, isNot(contains('terminal.send')));
  });

  test('prompt a una terminal que ya no existe: unknown_session', () async {
    fake.terminals.clear();
    final c = await connect();
    await c.next<HelloMessage>();
    c.send(const PromptMessage(sessionId: 's1', text: 'hola'));
    expect((await c.next<ErrorMessage>()).code, ErrorCode.unknownSession);
  });

  test('prompt con imagen: se guarda y su ruta va en el texto', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    final png = [0x89, 0x50, 0x4e, 0x47, 1, 2, 3];
    c.send(
      PromptMessage(
        sessionId: 's1',
        text: 'mira esto',
        images: [PromptImage(mime: 'image/png', data: base64.encode(png))],
      ),
    );
    await waitFor(() => fake.methods.contains('terminal.send'), what: 'prompt');
    final text = fake.paramsOf('terminal.send').single['text'] as String;
    final path = text.split('\n').last;
    expect(text, startsWith('mira esto\n\n/'));
    expect(path, endsWith('.png'));
    expect(File(path).readAsBytesSync(), png);
    expect(cleanPromptText(text), 'mira esto');

    c.send(
      const PromptMessage(
        sessionId: 's1',
        text: '',
        images: [PromptImage(mime: 'application/pdf', data: 'AAAA')],
      ),
    );
    final e = await c.next<ErrorMessage>();
    expect(e.code, ErrorCode.badRequest);
    expect(e.message, contains('no admitido'));
  });

  test('GET /images: pide el token y sirve la imagen', () async {
    final id = app.images!.put('image/png', base64.encode([1, 2, 3]))!;
    final http = HttpClient();
    addTearDown(http.close);
    Future<HttpClientResponse> get(String path, {String? bearer}) async {
      final req = await http.get('127.0.0.1', app.port, path);
      if (bearer != null) {
        req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $bearer');
      }
      return req.close();
    }

    final noAuth = await get('/images/$id');
    expect(noAuth.statusCode, HttpStatus.unauthorized);
    await noAuth.drain<void>();

    final full = await get('/images/$id?full=1', bearer: token);
    expect(full.statusCode, HttpStatus.ok);
    expect(full.headers.contentType?.mimeType, 'image/png');
    expect(await full.fold<List<int>>([], (a, b) => a..addAll(b)), [1, 2, 3]);

    final missing = await get('/images/${'0' * 24}.png?token=$token');
    expect(missing.statusCode, HttpStatus.notFound);
    await missing.drain<void>();
  });

  test('herdr caído: error herdr_unavailable', () async {
    await fake.stop();
    final c = await connect();
    await c.next<HelloMessage>();
    c.send(const PromptMessage(sessionId: 's1', text: 'hola'));
    expect((await c.next<ErrorMessage>()).code, ErrorCode.herdrUnavailable);
    fake = FakeHerdr('${tmp.path}/h2.sock');
    await fake.start();
  });

  test('interrupt: Escape; con pendiente lo libera antes', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    final h = pendings.open(
      Pending(
        requestId: 'r1',
        sessionId: 's1',
        kind: PendingKind.permission,
        toolName: 'Bash',
        createdAt: DateTime.now(),
      ),
    );
    await c.next<PendingMessage>();
    c.send(const InterruptMessage(sessionId: 's1'));
    final res = await h.result;
    expect(res.resolution, Resolution.released);
    await waitFor(() => fake.methods.contains('terminal.keys'), what: 'escape');
    expect(fake.paramsOf('terminal.keys').single, {
      'terminal': 't1',
      'keys': ['Escape'],
    });
  });

  test('pendientes: pending, respuesta de la app y pending.resolved', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    final h = pendings.open(
      Pending(
        requestId: 'r1',
        sessionId: 's1',
        kind: PendingKind.permission,
        toolName: 'Bash',
        toolInput: const {'command': 'git push'},
        createdAt: DateTime.now(),
      ),
    );
    final p = await c.next<PendingMessage>();
    expect(p.pending.requestId, 'r1');

    // Un suscriptor posterior lo recibe en el backlog.
    c.send(const SubscribeMessage(sessionId: 's1'));
    final b = await c.next<BacklogMessage>();
    expect(b.pending.single.requestId, 'r1');

    c.send(const PermissionMessage(requestId: 'r1', allow: true, always: true));
    final r = await c.next<PendingResolvedMessage>();
    expect(r.requestId, 'r1');
    expect(r.resolution, Resolution.allowed);
    expect((await h.result).body, isNotNull);

    c.send(const PermissionMessage(requestId: 'r1', allow: true));
    expect((await c.next<ErrorMessage>()).code, ErrorCode.unknownRequest);
    c.send(const ReleaseMessage(requestId: 'zz'));
    expect((await c.next<ErrorMessage>()).code, ErrorCode.unknownRequest);
  });

  test('answer a una pregunta', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    final h = pendings.open(
      Pending(
        requestId: 'q1',
        sessionId: 's1',
        kind: PendingKind.question,
        toolName: 'AskUserQuestion',
        toolInput: const {'questions': []},
        createdAt: DateTime.now(),
      ),
    );
    c.send(const AnswerMessage(requestId: 'q1', answers: {'¿A?': 'sí'}));
    final res = await h.result;
    expect(res.resolution, Resolution.answered);
    expect(res.body!['hookSpecificOutput']['updatedInput']['answers'], {
      '¿A?': 'sí',
    });
  });

  test('release desde la app y al desconectarse la última app', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    Pending mk(String id) => Pending(
      requestId: id,
      sessionId: 's1',
      kind: PendingKind.permission,
      toolName: 'Bash',
      createdAt: DateTime.now(),
    );
    final h1 = pendings.open(mk('r1'));
    c.send(const ReleaseMessage(requestId: 'r1'));
    expect((await h1.result).resolution, Resolution.released);

    final h2 = pendings.open(mk('r2'));
    await c.ws.close();
    expect(
      (await h2.result.timeout(const Duration(seconds: 3))).resolution,
      Resolution.released,
    );
    expect(app.clientCount, 0);
  });

  test('mensajes desconocidos o inválidos dan bad_request', () async {
    final c = await connect();
    await c.next<HelloMessage>();
    c.ws.add('{"type":"inventado"}');
    expect((await c.next<ErrorMessage>()).code, ErrorCode.badRequest);
    c.ws.add('no json');
    expect((await c.next<ErrorMessage>()).code, ErrorCode.badRequest);
  });

  group('abrir y cerrar', () {
    late String repo;
    late String linked;

    void git(String dir, List<String> args) {
      final r = Process.runSync('git', [
        '-C',
        dir,
        '-c',
        'user.name=t',
        '-c',
        'user.email=t@t',
        '-c',
        'commit.gpgsign=false',
        ...args,
      ]);
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }

    setUp(() {
      repo = '${Directory(tmp.path).resolveSymbolicLinksSync()}/repo';
      linked = '${repo}_a';
      Directory(repo).createSync();
      git(repo, ['init', '-q', '-b', 'main']);
      git(repo, ['commit', '-q', '--allow-empty', '-m', 'uno']);
      git(repo, ['worktree', 'add', '-q', '-b', 'feat/a', linked]);
      store.setWorkspaces(const [
        WorkspaceInfo(workspaceId: 'sp1', repoName: 'repo', branch: 'main'),
        WorkspaceInfo(
          workspaceId: 'sp2',
          branch: 'feat/a',
          isLinkedWorktree: true,
          parentWorkspaceId: 'sp1',
        ),
      ]);
      fake.add(terminalJson('t1', cwd: repo));
      fake.add(terminalJson('t2', cwd: linked, space: 'sp2'));
      fake.add(terminalJson('t3', cwd: linked, space: 'sp2', status: null));
    });

    Future<Conn> ready() async {
      final c = await connect();
      await c.next<HelloMessage>();
      return c;
    }

    test('nueva sesión: tab en el workspace, Claude y prompt', () async {
      final c = await ready();
      c.send(
        const OpenSessionMessage(
          opId: 'o1',
          workspaceId: 'sp1',
          prompt: 'Hola',
        ),
      );
      final ok = await c.next<SessionOpenedMessage>();
      expect(ok.opId, 'o1');
      expect(ok.paneId, 'tn1');
      expect(ok.workspaceId, 'sp1');
      await waitFor(
        () => fake.methods.contains('terminal.send'),
        what: 'prompt inicial',
      );
      final run = fake.paramsOf('terminal.run').single;
      expect(run['cwd'], repo);
      expect((run['labels'] as Map)['herdr.space'], 'sp1');
      expect(fake.paramsOf('terminal.send').single, {
        'terminal': 'tn1',
        'text': 'Hola',
      });
    });

    test('nueva sesión en worktree: rama nueva y space nuevo', () async {
      final c = await ready();
      c.send(
        const OpenSessionMessage(
          opId: 'o2',
          workspaceId: 'sp1',
          branch: 'feat/b',
          base: 'main',
        ),
      );
      final ok = await c.next<SessionOpenedMessage>();
      expect(ok.workspaceId, matches(r'^sp[0-9a-f]{32}$'));
      final run = fake.paramsOf('terminal.run').single;
      final cwd = run['cwd'] as String;
      expect(cwd, endsWith('/.herdr/worktrees/repo/feat-b'));
      expect(Directory(cwd).existsSync(), isTrue);
      expect((run['labels'] as Map)['herdr.space'], ok.workspaceId);
      expect(fake.methods, isNot(contains('terminal.send')));
    });

    test('si la rama ya existe con base, no se abre nada', () async {
      final c = await ready();
      c.send(
        const OpenSessionMessage(
          opId: 'o2',
          workspaceId: 'sp1',
          branch: 'feat/a',
          base: 'main',
        ),
      );
      final e = await c.next<ErrorMessage>();
      expect(e.code, ErrorCode.actionFailed);
      expect(e.requestId, 'o2');
      expect(fake.methods, isNot(contains('terminal.run')));
    });

    test('si Claude no arranca se cierra la tab y llega el error', () async {
      fake.handlers['terminal.get'] = (_) => FakeHerdr.error('finished');
      final c = await ready();
      c.send(const OpenSessionMessage(opId: 'o3', workspaceId: 'sp1'));
      final e = await c.next<ErrorMessage>();
      expect(e.code, ErrorCode.actionFailed);
      expect(e.requestId, 'o3');
      expect(e.message, contains('ya no existe'));
      await waitFor(
        () => fake.methods.contains('terminal.kill'),
        what: 'cierre',
      );
    });

    test('con un diálogo al arrancar la terminal se queda', () async {
      fake.handlers['terminal.get'] = (_) => {
        'result': terminalJson('tn1', status: 'blocked'),
      };
      final c = await ready();
      c.send(
        const OpenSessionMessage(
          opId: 'o3',
          workspaceId: 'sp1',
          prompt: 'Hola',
        ),
      );
      final e = await c.next<ErrorMessage>();
      expect(e.requestId, 'o3');
      expect(e.message, contains('no se ha enviado'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(fake.methods, isNot(contains('terminal.kill')));
      expect(fake.methods, isNot(contains('terminal.send')));
    });

    test('workspace desconocido o rama con espacios: bad_request', () async {
      final c = await ready();
      c.send(const OpenSessionMessage(opId: 'o4', workspaceId: 'nope'));
      var e = await c.next<ErrorMessage>();
      expect(e.code, ErrorCode.badRequest);
      expect(e.requestId, 'o4');
      c.send(
        const OpenSessionMessage(
          opId: 'o5',
          workspaceId: 'sp1',
          branch: 'mi rama',
        ),
      );
      e = await c.next<ErrorMessage>();
      expect(e.requestId, 'o5');
      expect(fake.methods, isEmpty);
    });

    test('cerrar sesión cierra su terminal', () async {
      final c = await ready();
      c.send(const CloseSessionMessage(sessionId: 's1'));
      await waitFor(
        () => fake.methods.contains('terminal.kill'),
        what: 'cierre',
      );
      expect(fake.paramsOf('terminal.kill').single, {'terminal': 't1'});
      // Ya cerrada: no es un error.
      fake.handlers['terminal.kill'] = (_) => FakeHerdr.error('finished');
      c.send(const CloseSessionMessage(sessionId: 's1'));
      c.send(const PingMessage());
      await waitFor(
        () => fake.paramsOf('terminal.kill').length == 2,
        what: 'segundo cierre',
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(c.messages.whereType<ErrorMessage>(), isEmpty);
    });

    Future<ErrorMessage> removeFails(String workspaceId) async {
      final c = await ready();
      c.send(RemoveWorktreeMessage(workspaceId: workspaceId));
      return c.next<ErrorMessage>();
    }

    test('quitar worktree: solo enlazados', () async {
      expect((await removeFails('sp1')).code, ErrorCode.badRequest);
      expect(fake.methods, isEmpty);
    });

    test('quitar worktree: cierra sus terminales y lo borra', () async {
      final c = await ready();
      c.send(const RemoveWorktreeMessage(workspaceId: 'sp2'));
      await waitFor(
        () => !Directory(linked).existsSync(),
        what: 'worktree quitado',
      );
      expect(
        fake.paramsOf('terminal.kill').map((p) => p['terminal']),
        unorderedEquals(['t2', 't3']),
      );
      expect(c.messages.whereType<ErrorMessage>(), isEmpty);
    });

    test('quitar worktree sucio: no cierra nada', () async {
      File('$linked/nuevo.txt').writeAsStringSync('x');
      final e = await removeFails('sp2');
      expect(e.code, ErrorCode.actionFailed);
      expect(e.requestId, 'sp2');
      expect(e.message, contains('sin commitear'));
      expect(fake.methods, isNot(contains('terminal.kill')));
      expect(Directory(linked).existsSync(), isTrue);
    });

    test('quitar worktree con terminales ajenas dentro: se niega', () async {
      Directory('$linked/sub').createSync();
      fake.add(
        terminalJson(
          't4',
          cwd: repo,
          foregroundCwd: '$linked/sub',
          space: null,
          status: null,
        ),
      );
      final e = await removeFails('sp2');
      expect(e.code, ErrorCode.actionFailed);
      expect(e.message, contains('otras terminales'));
      expect(fake.methods, isNot(contains('terminal.kill')));
      expect(Directory(linked).existsSync(), isTrue);
    });

    test('quitar worktree bloqueado: no cierra nada', () async {
      git(repo, ['worktree', 'lock', linked]);
      final e = await removeFails('sp2');
      expect(e.message, contains('bloqueado'));
      expect(fake.methods, isNot(contains('terminal.kill')));
    });

    test('quitar worktree: si el workspace tiene terminales fuera, no cierra '
        'nada', () async {
      fake.add(
        terminalJson('t5', cwd: repo, space: 'sp2', tab: 'tb9', status: null),
      );
      final e = await removeFails('sp2');
      expect(e.message, contains('fuera del worktree'));
      expect(fake.methods, isNot(contains('terminal.kill')));
      expect(Directory(linked).existsSync(), isTrue);
    });

    test('quitar worktree: si las terminales no mueren, se queda', () async {
      fake.handlers['terminal.kill'] = (_) => {'result': <String, dynamic>{}};
      final e = await removeFails('sp2');
      expect(e.message, contains('cerrarse'));
      expect(Directory(linked).existsSync(), isTrue);
    });
  });
}
