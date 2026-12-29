import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/herdr_client.dart';
import 'package:therd_protocol/protocol.dart';

import 'support.dart';

Matcher herdrError(String code) =>
    throwsA(isA<HerdrException>().having((e) => e.code, 'code', code));

void main() {
  late Directory tmp;
  late FakeHerdr fake;
  late FakeClaude claude;
  late HerdrClient client;

  setUp(() async {
    tmp = makeTemp('herdr');
    fake = FakeHerdr('${tmp.path}/h.sock');
    await fake.start();
    claude = FakeClaude(tmp.path);
    client = HerdrClient(
      fake.path,
      sessions: claude.sessions,
      requestTimeout: const Duration(seconds: 2),
      maxBackoff: const Duration(milliseconds: 100),
      shell: '/usr/bin/zsh',
    );
  });

  tearDown(() async {
    await client.stop();
    await fake.stop();
    tmp.deleteSync(recursive: true);
  });

  test('deriveStatus', () {
    SessionStatus d(String? s, [int turn = 0, int seen = 0, bool p = false]) =>
        deriveStatus(state: s, turn: turn, seen: seen, turnPending: p);
    expect(d('working'), SessionStatus.working);
    expect(d('blocked'), SessionStatus.blocked);
    expect(d('error'), SessionStatus.blocked);
    expect(d('idle', 5, 1), SessionStatus.idle);
    expect(d('done', 5, 4), SessionStatus.done);
    expect(d('done', 5, 5), SessionStatus.idle);
    expect(d('done', 5, 5, true), SessionStatus.done);
    expect(d(null, 5, 1), SessionStatus.unknown);
  });

  test('habla JSON-RPC 2.0 y la clase del error es data.kind', () async {
    fake.handlers['x'] = (_) => FakeHerdr.error('blocked', 'en un diálogo');
    await expectLater(
      client.call('x'),
      throwsA(
        isA<HerdrException>()
            .having((e) => e.isBlocked, 'isBlocked', isTrue)
            .having((e) => e.message, 'message', 'en un diálogo'),
      ),
    );
    expect(fake.requests.single['jsonrpc'], '2.0');
  });

  test('socket inexistente o sin respuesta: unavailable', () async {
    final c = HerdrClient('${tmp.path}/no.sock');
    await expectLater(c.agentList(), herdrError('unavailable'));
    final mute = await ServerSocket.bind(
      InternetAddress('${tmp.path}/m.sock', type: InternetAddressType.unix),
      0,
    );
    mute.listen((_) {});
    final slow = HerdrClient(
      '${tmp.path}/m.sock',
      requestTimeout: const Duration(milliseconds: 100),
    );
    await expectLater(slow.call('terminal.list'), herdrError('unavailable'));
    await mute.close();
  });

  test('agentList: locales y vivas, con la sesión del registro', () async {
    claude.add(100, 'sess-a', terminal: 't1');
    // Envoltorio en primer plano: se cruza por HC_TERMINAL_ID.
    claude.add(200, 'sess-b', terminal: 't2');
    fake
      ..add(
        terminalJson(
          't1',
          pid: 100,
          status: 'done',
          turn: 4,
          seen: 3,
          title: 'Mi tarea',
          foregroundCwd: '/repo',
          space: 'spA',
          tab: 'tbA',
        ),
      )
      ..add(
        terminalJson('t2', pid: 201, status: 'error', fgName: 'x', space: null),
      )
      ..add(terminalJson('t3', status: null))
      ..add(terminalJson('otra/t1', pid: 100))
      ..add(terminalJson('t4', state: 'finished'));
    final agents = await client.agentList();
    expect(agents.map((a) => a.paneId), ['t1', 't2', 't3']);
    final a = agents.first;
    expect(a.isClaude, isTrue);
    expect(a.sessionId, 'sess-a');
    expect(a.pid, 100);
    expect(a.status, SessionStatus.done);
    expect((a.turn, a.seen), (4, 3));
    expect(a.title, 'Mi tarea');
    expect((a.cwd, a.foregroundCwd), ('/tmp/proyecto', '/repo'));
    expect((a.workspaceId, a.tabId), ('spA', 'tbA'));
    expect(agents[1].sessionId, 'sess-b');
    expect(agents[1].status, SessionStatus.blocked);
    expect(agents[1].workspaceId, '');
    expect(agents[2].isClaude, isFalse);
    expect(agents[2].status, SessionStatus.unknown);
  });

  test('sin registro no hay sesión aunque sea Claude', () async {
    fake.add(terminalJson('t1'));
    final a = (await client.agentList()).single;
    expect(a.agent, 'claude');
    expect(a.isClaude, isFalse);
  });

  test('spaceList: nombres, números y documento raro', () async {
    fake.spaces = [
      {
        'id': 'sp1',
        'folder': '/repo',
        'tabs': [
          {'id': 'tb1'},
          {'id': 'tb2', 'name': 'pruebas'},
        ],
      },
      {'name': 'sin id'},
      {'id': 'sp3', 'name': 'therd'},
    ];
    final spaces = await client.spaceList();
    expect(spaces.map((s) => (s.id, s.name, s.number)), [
      ('sp1', '', 1),
      ('sp3', 'therd', 3),
    ]);
    expect(spaces.first.folder, '/repo');
    expect(spaces.first.tabs.map((t) => (t.label, t.number)), [
      ('1', 1),
      ('pruebas', 2),
    ]);
    expect(spaces.first.tabs.first.workspaceId, 'sp1');

    for (final value in [
      null,
      'x',
      <String, Object>{'spaces': 3},
    ]) {
      fake.handlers['doc.get'] = (_) => {
        'result': {'version': 0, 'value': value},
      };
      expect(await client.spaceList(), isEmpty);
    }
  });

  test('leer, teclas, prompt y submitText', () async {
    fake.add(terminalJson('t1'));
    fake.screens['t1'] = 'pantalla';
    expect(await client.readVisible('t1'), 'pantalla');
    expect(fake.paramsOf('terminal.read').single, {
      'terminal': 't1',
      'lines': 0,
    });
    await client.sendKeys('t1', ['Down', 'Tab']);
    await client.prompt('t1', 'hola\nmundo');
    await client.submitText('t1', 'sí');
    expect(fake.paramsOf('terminal.keys').single, {
      'terminal': 't1',
      'keys': ['Down', 'Tab'],
    });
    expect(fake.paramsOf('terminal.send'), [
      {'terminal': 't1', 'text': 'hola\nmundo'},
      {'terminal': 't1', 'text': 'sí', 'force': true},
    ]);
  });

  test('no escribe nada si Claude ya no está en primer plano', () async {
    claude.add(100, 'sess-a', terminal: 't1');
    fake
      ..add(terminalJson('t1', status: null, pid: 555))
      ..add(terminalJson('t2', app: 'codex'))
      ..add(terminalJson('t3', fgName: 'bash'));
    for (final pane in ['t1', 't2', 't3', 'otra/t1']) {
      await expectLater(client.prompt(pane, 'rm x'), herdrError('not_claude'));
      await expectLater(
        client.submitText(pane, 'rm x'),
        herdrError('not_claude'),
      );
      await expectLater(
        client.sendKeys(pane, ['Enter']),
        herdrError('not_claude'),
      );
    }
    expect(fake.methods, isNot(contains('terminal.send')));
    expect(fake.methods, isNot(contains('terminal.keys')));

    // Registrado por pid: vale aunque no reporte estado.
    fake.add(terminalJson('t1', status: null, pid: 100));
    await client.prompt('t1', 'hola');
    expect(fake.paramsOf('terminal.send'), hasLength(1));
  });

  test('awaitQuiet no escribe, y si no hay silencio lanza', () async {
    fake.add(terminalJson('t1'));
    await client.awaitQuiet('t1');
    expect(fake.paramsOf('terminal.keys').single['keys'], isEmpty);
  });

  test('texto a un diálogo: si herdr no contesta, se cierra la conexión, que '
      'es lo que cancela un envío aún sin escribir', () async {
    claude.add(100, 'sess-a', terminal: 't1');
    fake.add(terminalJson('t1', pid: 100));
    final closed = Completer<void>();
    final silent = await ServerSocket.bind(
      InternetAddress('${tmp.path}/s.sock', type: InternetAddressType.unix),
      0,
    );
    silent.listen((s) {
      var send = false;
      s.listen(
        (data) {
          final line = String.fromCharCodes(data);
          send = line.contains('terminal.send');
          if (!send) {
            s.write(
              '{"jsonrpc":"2.0","id":1,"result":{"state":"live",'
              '"status":{"app":"claude-code"},'
              '"foreground":{"pid":100,"name":"claude"}}}\n',
            );
          }
        },
        onDone: () {
          if (send && !closed.isCompleted) closed.complete();
        },
      );
    });
    final slow = HerdrClient(
      '${tmp.path}/s.sock',
      sessions: claude.sessions,
      dialogSendTimeout: const Duration(milliseconds: 100),
      quietTimeout: const Duration(milliseconds: 100),
    );
    await expectLater(slow.submitText('t1', 'no'), herdrError('unavailable'));
    await closed.future.timeout(const Duration(seconds: 2));
    await silent.close();
  });

  test('claude -p en primer plano: no se le escribe', () async {
    // Sin registro aún, se ve en sus argumentos.
    fake.add(terminalJson('t1', pid: 100));
    (fake.terminals['t1']!['foreground'] as Map)['argv'] = [
      'claude',
      '-p',
      'x',
    ];
    await expectLater(client.prompt('t1', 'rm x'), herdrError('not_claude'));
    // Y con registro, por su entrypoint.
    claude.add(200, 'sess-p', terminal: 't2', entrypoint: 'sdk-cli');
    fake.add(terminalJson('t2', pid: 200));
    await expectLater(client.prompt('t2', 'rm x'), herdrError('not_claude'));
    expect(fake.methods, isNot(contains('terminal.send')));
    final agents = await client.agentList();
    expect(agents.where((a) => a.isClaude), isEmpty);
  });

  test('con claude delante y sin registro, no se toma la sesión de otro '
      'proceso de la terminal', () async {
    claude.add(300, 'anidada', terminal: 't1');
    fake.add(terminalJson('t1', pid: 100));
    final a = (await client.agentList()).single;
    expect(a.sessionId, isNull);
    expect(a.agent, 'claude');
  });

  test('runClaude, waitReady y paneClose', () async {
    final pane = await client.runClaude(cwd: '/repo', workspaceId: 'spA');
    final run = fake.paramsOf('terminal.run').single;
    expect(run['argv'], [
      '/usr/bin/zsh',
      '-ic',
      'claude; exec /usr/bin/zsh -i',
    ]);
    expect(run['cwd'], '/repo');
    expect(run['no_parent'], isTrue);
    expect(run['keep'], isTrue);
    expect(run['labels']['herdr.space'], 'spA');
    expect(run['labels']['herdr.tab'], matches(r'^tb[0-9a-f]{32}$'));
    expect(HerdrClient.newSpaceId(), matches(r'^sp[0-9a-f]{32}$'));

    fake.terminals[pane]!['status'] = null;
    Timer(const Duration(milliseconds: 80), () => fake.setStatus(pane, 'idle'));
    await client.waitReady(pane, poll: const Duration(milliseconds: 10));

    fake.setStatus(pane, 'blocked', msg: 'trust this folder');
    await expectLater(client.waitReady(pane), herdrError('blocked'));
    fake.setStatus(pane, null);
    await expectLater(
      client.waitReady(
        pane,
        timeout: const Duration(milliseconds: 50),
        poll: const Duration(milliseconds: 10),
      ),
      herdrError('unavailable'),
    );

    await client.paneClose(pane);
    expect(fake.paramsOf('terminal.kill').single, {'terminal': pane});
    await expectLater(client.waitReady(pane), herdrError('finished'));
  });

  test('waitReady: idle con la shell aún en primer plano no basta', () async {
    fake.add(terminalJson('t1', status: 'idle', fgName: 'zsh'));
    Timer(const Duration(milliseconds: 80), () {
      fake.add(terminalJson('t1', status: 'idle'));
    });
    await client.waitReady('t1', poll: const Duration(milliseconds: 10));
    await client.prompt('t1', 'hola');
    expect(fake.paramsOf('terminal.send').single['text'], 'hola');
  });

  test('markSeen: solo en done sin ver y nunca baja', () async {
    fake
      ..add(terminalJson('t1', status: 'done', turn: 8, seen: 7))
      ..add(terminalJson('t2', status: 'done', turn: 8, seen: 9))
      ..add(terminalJson('t3', status: 'blocked', turn: 8))
      ..add(terminalJson('t4', status: 'done', turn: 2));
    for (final pane in ['t1', 't2', 't3', 't4']) {
      await client.markSeen(pane);
    }
    expect(fake.paramsOf('terminal.label'), [
      {
        'terminal': 't1',
        'labels': {'herdr.seen': '8'},
      },
      {
        'terminal': 't4',
        'labels': {'herdr.seen': '2'},
      },
    ]);
  });

  group('eventos', () {
    late List<HerdrEvent> events;

    Future<void> connect() async {
      events = [];
      client.events.listen(events.add);
      client.startEvents();
      await waitFor(
        () => events.any((e) => e.event == 'connected'),
        what: 'connected',
      );
    }

    List<(String?, SessionStatus?)> statuses() => [
      for (final e in events)
        if (e.event == 'status') (e.paneId, e.status),
    ];

    /// Espera a que el cliente haya procesado todo lo emitido hasta ahora.
    Future<void> flush() async {
      final n = events.length;
      fake.emit('doc', null, {'name': 'herdr-app', 'version': 1});
      await waitFor(() => events.length > n && events.last.paneId == null);
      events.removeLast();
    }

    test('status antes que turn no da un falso visto', () async {
      fake.add(terminalJson('t1', status: 'idle', turn: 3, seen: 3));
      await connect();
      expect(fake.paramsOf('events.subscribe').single, isEmpty);
      fake.setStatus('t1', 'working');
      fake.endTurn('t1');
      await flush();
      expect(statuses(), [
        ('t1', SessionStatus.working),
        ('t1', SessionStatus.done),
      ]);
      // herdr-app la mira: pasa a idle.
      await client.markSeen('t1');
      await waitFor(() => statuses().length == 3, what: 'visto');
      expect(statuses().last, ('t1', SessionStatus.idle));
    });

    test('blocked, /clear a idle y repetidos', () async {
      fake.add(terminalJson('t1', status: 'working'));
      await connect();
      fake.endTurn('t1', state: 'blocked');
      fake.setStatus('t1', 'blocked', msg: 'otra cosa');
      fake.setStatus('t1', 'idle');
      await flush();
      expect(statuses(), [
        ('t1', SessionStatus.blocked),
        ('t1', SessionStatus.idle),
      ]);
    });

    test('changed: solo lo que obliga a refrescar y solo local', () async {
      fake.add(terminalJson('t1', title: 'a'));
      await connect();
      fake
        ..emit('title', 't1', {'title': 'a'})
        ..emit('size', 't1', {})
        ..emit('title', 'otra/t1', {'title': 'z'})
        ..emit('finished', 'otra/t1', {})
        ..emit('doc', null, {'name': 'ajeno', 'version': 2});
      await flush();
      expect(events.where((e) => e.event != 'connected'), isEmpty);
      fake
        ..emit('title', 't1', {'title': 'b'})
        ..emit('labels', 't1', {
          'labels': {'herdr.space': 'sp2', 'herdr.tab': 'tb1'},
        })
        ..emit('created', 't2', terminalJson('t2'))
        ..finish('t2');
      await flush();
      expect(events.where((e) => e.event == 'changed').map((e) => e.paneId), [
        't1',
        't1',
        't2',
        't2',
      ]);
    });

    test('reconecta y avisa de lo que cambió mientras tanto', () async {
      fake.add(terminalJson('t1', status: 'working'));
      await connect();
      fake.dropSubscribers();
      fake.terminals['t1']!['status'] = {
        'app': 'claude-code',
        'state': 'blocked',
      };
      await waitFor(() => fake.subscriberCount == 1, what: 'reconexión');
      await waitFor(() => statuses().isNotEmpty, what: 'estado');
      expect(statuses(), [('t1', SessionStatus.blocked)]);
    });

    test('missed: vuelve a suscribirse y pide refrescar', () async {
      await connect();
      fake.missed();
      await waitFor(
        () => events.any((e) => e.event == 'changed'),
        what: 'changed',
      );
      expect(fake.paramsOf('events.subscribe'), hasLength(2));
    });

    test('sin latido reconecta', () async {
      await client.stop();
      client = HerdrClient(
        fake.path,
        idleTimeout: const Duration(milliseconds: 200),
        maxBackoff: const Duration(milliseconds: 50),
      );
      await connect();
      await waitFor(
        () => fake.paramsOf('events.subscribe').length >= 2,
        what: 'reconexión',
      );
    });

    test('si herdr no está, reintenta hasta que aparece', () async {
      await fake.stop();
      events = [];
      client.events.listen(events.add);
      client.startEvents();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(client.eventsConnected, isFalse);
      fake = FakeHerdr('${tmp.path}/h.sock');
      await fake.start();
      await waitFor(() => client.eventsConnected, what: 'conexión');
    });
  });
}
