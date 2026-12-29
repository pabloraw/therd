import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/claude_sessions.dart';
import 'package:therd_daemon/src/config.dart';
import 'package:therd_daemon/src/daemon.dart';
import 'package:therd_daemon/src/session_store.dart';
import 'package:therd_daemon/src/worktrees.dart';
import 'package:therd_protocol/protocol.dart';

import 'support.dart';

/// Git de mentira que cuenta las preguntas.
class FakeWorktrees extends Worktrees {
  final Map<String, WorktreeInfo> repos = {};
  final asked = <String>[];

  @override
  Future<WorktreeInfo?> info(String cwd) async {
    asked.add(cwd);
    return repos[cwd];
  }
}

/// Registro que puede tardar en leerse: deja la lista de terminales a medio
/// aplicar.
class SlowSessions extends ClaudeSessions {
  SlowSessions(FakeClaude claude)
    : super(claude.sessionsDir, procDir: claude.procDir);

  Future<void>? hold;

  @override
  Future<Map<int, ClaudeSession>> read() async {
    await hold;
    return super.read();
  }
}

Map<String, dynamic> space(
  String id, {
  String name = '',
  String? folder,
  List<String> tabs = const [],
}) => {
  'id': id,
  'name': name,
  'folder': folder,
  'tabs': [
    for (final t in tabs) {'id': t, 'name': ''},
  ],
};

void main() {
  late Directory tmp;
  late FakeHerdr fake;
  late FakeClaude claude;
  late SlowSessions sessions;
  late FakeWorktrees git;
  late Daemon daemon;

  setUp(() async {
    tmp = makeTemp('dmn');
    fake = FakeHerdr('${tmp.path}/hc.sock');
    await fake.start();
    claude = FakeClaude(tmp.path);
    sessions = SlowSessions(claude);
    git = FakeWorktrees();
    daemon = Daemon(
      paths: TherdPaths(home: tmp.path, herdrSocket: fake.path),
      config: TherdConfig(token: 't', hookPort: 0, appPort: 0),
      appHost: '127.0.0.1',
      claudeSessions: sessions,
      worktrees: git,
    );
  });

  tearDown(() async {
    await daemon.stop();
    await fake.stop();
    tmp.deleteSync(recursive: true);
  });

  void terminal(
    String address,
    int pid,
    String? sessionId, {
    String? status = 'idle',
    int turn = 0,
    String? workspace = 'sp1',
    String? tab = 'tb1',
    String cwd = '/repo',
  }) {
    fake.add(
      terminalJson(
        address,
        pid: pid,
        status: status,
        turn: turn,
        space: workspace,
        tab: tab,
        cwd: cwd,
      ),
    );
    if (sessionId != null) claude.add(pid, sessionId);
  }

  List<String> ids() => [for (final s in daemon.store.sessions) s.sessionId];

  test('sesiones con su tab y workspaces con repo, rama y padre', () async {
    git.repos['/repo'] = const WorktreeInfo(
      repoName: 'repo',
      branch: 'main',
      checkout: '/repo',
      mainCheckout: '/repo',
    );
    git.repos['/wt/uno'] = const WorktreeInfo(
      repoName: 'repo',
      branch: 'feat/uno',
      checkout: '/wt/uno',
      mainCheckout: '/repo',
      isLinked: true,
    );
    fake.spaces = [
      space('sp1', folder: '/otro', tabs: ['tb1', 'tb2']),
      space('sp2', name: 'uno', folder: '/wt/uno'),
      space('sp3', folder: '/home/x/suelta'),
    ];
    // La primera terminal de sp1 es la de la primera tab, no la primera lista.
    terminal('t2', 12, 's2', tab: 'tb2', cwd: '/otro');
    terminal('t1', 11, 's1', tab: 'tb1', cwd: '/repo');
    // Un space que el documento aún no tiene.
    terminal('t3', 13, 's3', workspace: 'sp9', tab: 'tb9', cwd: '/repo');

    await daemon.refreshAgents();

    final s2 = daemon.store.info('s2')!;
    expect((s2.paneId, s2.tabLabel, s2.tabNumber), ('t2', '2', 2));
    expect(daemon.store.workspaces, const [
      WorkspaceInfo(
        workspaceId: 'sp1',
        number: 1,
        label: 'repo',
        repoName: 'repo',
        branch: 'main',
      ),
      WorkspaceInfo(
        workspaceId: 'sp2',
        number: 2,
        label: 'uno',
        repoName: 'repo',
        branch: 'feat/uno',
        isLinkedWorktree: true,
        parentWorkspaceId: 'sp1',
      ),
      WorkspaceInfo(workspaceId: 'sp3', number: 3, label: 'suelta'),
      WorkspaceInfo(
        workspaceId: 'sp9',
        number: 4,
        label: 'repo',
        repoName: 'repo',
        branch: 'main',
      ),
    ]);
    await waitFor(() => daemon.store.info('s1')?.branch == 'main');

    // Lo preguntado a git se reutiliza en el siguiente refresco.
    final asked = git.asked.length;
    await daemon.refreshAgents();
    expect(git.asked.length, asked);
  });

  test('/clear retira la sesión anterior del pane', () async {
    terminal('t1', 11, 'antes');
    await daemon.refreshAgents();
    expect(ids(), ['antes']);

    claude.add(11, 'despues');
    await daemon.refreshAgents();
    expect(ids(), ['despues']);
    expect(daemon.store.sessionIdForPane('t1'), 'despues');
  });

  test('un registro ilegible se tolera un refresco', () async {
    terminal('t1', 11, 's1');
    await daemon.refreshAgents();
    claude.remove(11);
    await daemon.refreshAgents();
    expect(ids(), ['s1']);
    await daemon.refreshAgents();
    expect(ids(), isEmpty);
  });

  test('un hook no quita el pane a otra sesión', () async {
    terminal('t1', 11, 's1');
    await daemon.refreshAgents();
    daemon.store.upsertSession('hijo', paneId: 't1');
    expect(daemon.store.sessionIdForPane('t1'), 's1');
    expect(daemon.store.info('hijo')!.paneId, isNull);
  });

  group('sin space y fuera de herdr', () {
    Future<void> hook(
      String name,
      String sessionId, {
      String terminal = '',
      Map<String, dynamic> body = const {},
    }) async {
      final client = HttpClient();
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${daemon.hookServer.port}/hook'),
      );
      req.headers
        ..contentType = ContentType.json
        ..set('authorization', 'Bearer t')
        ..set('x-hc-terminal', terminal);
      req.write(
        jsonEncode({'hook_event_name': name, 'session_id': sessionId, ...body}),
      );
      expect((await req.close()).statusCode, 204);
      client.close();
    }

    /// App conectada; devuelve el WebSocket y lo que va llegando.
    Future<(WebSocket, List<Message>)> app() async {
      final ws = await WebSocket.connect(
        'ws://127.0.0.1:${daemon.appServer.port}/?token=t',
      );
      final got = <Message>[];
      ws.listen((d) => got.add(decodeMessage(d as String)));
      await waitFor(() => got.isNotEmpty, what: 'hello');
      return (ws, got);
    }

    test('la app recibe terminal sin space, o ninguna terminal', () async {
      terminal('t34', 11, 'suelta', workspace: null, tab: null);
      await daemon.start();
      await hook('SessionStart', 'fuera', body: {'cwd': '/otra'});
      await waitFor(() => daemon.store.has('fuera'));
      await daemon.refreshAgents();

      final (ws, got) = await app();
      final by = {
        for (final s in (got.first as HelloMessage).sessions) s.sessionId: s,
      };
      expect((by['suelta']!.paneId, by['suelta']!.workspaceId), ('t34', ''));
      expect((by['fuera']!.paneId, by['fuera']!.workspaceId), (null, null));

      // A la suelta se le escribe; a la de fuera, no.
      ws.add(const PromptMessage(sessionId: 'suelta', text: 'hola').encode());
      await waitFor(() => fake.methods.contains('terminal.send'));
      expect(fake.paramsOf('terminal.send').single, {
        'terminal': 't34',
        'text': 'hola',
      });
      ws.add(const PromptMessage(sessionId: 'fuera', text: 'hola').encode());
      await waitFor(() => got.any((m) => m is ErrorMessage));
      expect(fake.paramsOf('terminal.send'), hasLength(1));
      await ws.close();
    });

    test('un diálogo de una sesión sin space se contesta', () async {
      terminal('t34', 11, 'suelta', workspace: null, tab: null);
      fake.screens['t34'] = File(
        'test/fixtures/permiso_bash.txt',
      ).readAsStringSync();
      final keys = <Object?>[];
      fake.handlers['terminal.keys'] = (req) {
        final k = (req['params'] as Map)['keys'] as List;
        if (k.isNotEmpty) {
          keys.add([(req['params'] as Map)['terminal'], ...k]);
          fake.screens['t34'] = '';
        }
        return {'result': <String, dynamic>{}};
      };
      await daemon.start();
      await hook(
        'PermissionRequest',
        'suelta',
        terminal: 't34',
        body: {
          'tool_name': 'Bash',
          'tool_input': {'command': 'touch prueba.txt'},
        },
      );
      await waitFor(() => daemon.pendings.forSession('suelta').isNotEmpty);

      final (ws, got) = await app();
      ws.add(const SubscribeMessage(sessionId: 'suelta').encode());
      await waitFor(() => got.any((m) => m is BacklogMessage));
      final p = got.whereType<BacklogMessage>().single.pending.single;
      ws.add(PermissionMessage(requestId: p.requestId, allow: true).encode());
      await waitFor(() => keys.isNotEmpty);
      expect(keys, [
        ['t34', '1'],
      ]);
      await ws.close();
    });

    test('la terminal de un hook no vale si herdr-core no la tiene', () async {
      terminal('t2', 12, null, status: null, workspace: 'sp2');
      await daemon.start();
      await hook('SessionStart', 'huérfana', terminal: 't9');
      await hook('SessionStart', 'viva', terminal: 't2');
      await waitFor(() => daemon.store.has('viva'));
      expect(daemon.store.info('huérfana')!.paneId, 't9');

      await daemon.refreshAgents();
      expect(daemon.store.info('huérfana')!.paneId, isNull);
      final viva = daemon.store.info('viva')!;
      expect((viva.paneId, viva.workspaceId), ('t2', 'sp2'));

      // Sus hooks la siguen mandando.
      await hook('Stop', 'huérfana', terminal: 't9');
      await waitFor(
        () => daemon.store.info('huérfana')!.status == SessionStatus.idle,
      );
      expect(daemon.store.info('huérfana')!.paneId, isNull);

      // Si Claude aparece de verdad en ella, manda el registro.
      terminal('t9', 19, 'huérfana', workspace: null);
      await daemon.refreshAgents();
      expect(daemon.store.info('huérfana')!.paneId, 't9');
    });

    test(
      'una terminal nacida durante el refresco no se da por muerta',
      () async {
        await daemon.start();
        final held = Completer<void>();
        sessions.hold = held.future;
        fake.requests.clear();
        final refresh = daemon.refreshAgents();
        await waitFor(() => fake.methods.contains('terminal.list'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        daemon.store.upsertSession('nueva', paneId: 't5');
        held.complete();
        await refresh;
        expect(daemon.store.info('nueva')!.paneId, 't5');
      },
    );
  });

  test('lo visto sigue al estado, sin marcar un turno en curso', () async {
    AssistantTextItem text(String id) => AssistantTextItem(
      id: id,
      sessionId: 's1',
      seq: 0,
      timestamp: DateTime.utc(2026),
      text: 'x',
    );
    terminal('t1', 11, 's1');
    await daemon.refreshAgents();
    final store = daemon.store;
    store.ingest('s1', text('a'));
    expect(store.info('s1')!.seenSeq, 1);

    // El hook avisa del turno antes que herdr.
    store.setStatus('s1', SessionStatus.working);
    store.ingest('s1', text('b'));
    expect(store.info('s1')!.seenSeq, 1);

    fake.terminals['t1']!['status'] = {'app': 'claude-code', 'state': 'done'};
    fake.terminals['t1']!['turn'] = 1;
    await daemon.refreshAgents();
    expect(store.herdrStatusOf('s1'), SessionStatus.done);
    expect(store.info('s1')!.seenSeq, 1);

    // Visto en el PC.
    fake.terminals['t1']!['labels'] = {'herdr.space': 'sp1', 'herdr.seen': '1'};
    await daemon.refreshAgents();
    expect(store.info('s1')!.seenSeq, 2);
  });

  test(
    'un estado llegado durante el refresco no se pisa con la lista',
    () async {
      terminal('t1', 11, 's1', status: 'working');
      await daemon.start();
      await waitFor(() => daemon.herdr.eventsConnected);
      await daemon.refreshAgents();
      expect(daemon.store.info('s1')!.status, SessionStatus.working);

      // Con la lista ya leída (`working`) y sin aplicar, llega `blocked`.
      final held = Completer<void>();
      sessions.hold = held.future;
      fake.requests.clear();
      final refresh = daemon.refreshAgents();
      await waitFor(() => fake.methods.contains('terminal.list'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final seen = <SessionStatus>[];
      final sub = daemon.store.events.listen((e) {
        if (e is StatusChanged) seen.add(e.status);
      });
      fake.setStatus('t1', 'blocked');
      await waitFor(
        () => daemon.store.info('s1')!.status == SessionStatus.blocked,
      );
      held.complete();
      await refresh;
      expect(daemon.store.info('s1')!.status, SessionStatus.blocked);
      expect(daemon.store.herdrStatusOf('s1'), SessionStatus.blocked);
      expect(seen, [SessionStatus.blocked]);
      await sub.cancel();
    },
  );
}
