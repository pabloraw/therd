import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/herdr_client.dart';
import 'package:therd_daemon/src/hook_event.dart';
import 'package:therd_daemon/src/hook_router.dart';
import 'package:therd_daemon/src/pending.dart';
import 'package:therd_daemon/src/session_store.dart';
import 'package:therd_daemon/src/terminal_dialogs.dart';
import 'package:therd_daemon/src/transcript_tailer.dart';
import 'package:therd_protocol/protocol.dart';

import 'support.dart';

String fixture(String name) =>
    File('test/fixtures/$name.txt').readAsStringSync();

void main() {
  late SessionStore store;
  late PendingManager pendings;
  late TranscriptHub hub;
  late HookRouter router;
  late FakeTerminal term;

  setUp(() {
    store = SessionStore()..upsertSession('s1', paneId: 't1');
    pendings = PendingManager(timeout: const Duration(seconds: 5));
    hub = TranscriptHub(store);
    term = FakeTerminal(fixture('permiso_bash'));
    router = HookRouter(
      store: store,
      hub: hub,
      pendings: pendings,
      projectsDir: '/tmp/no-existe',
      plansDir: '/tmp/no-existe/plans',
      hasClients: () => false,
      terminal: term,
      terminalPoll: const Duration(milliseconds: 10),
      keyPause: Duration.zero,
      confirmAttempts: 5,
      planFallbackDelay: const Duration(milliseconds: 30),
      hookAnswerGrace: Duration.zero,
    );
  });

  tearDown(() async {
    router.dispose();
    await hub.stop();
    pendings.dispose();
  });

  HookEvent permission({
    String tool = 'Bash',
    Map<String, dynamic> input = const {'command': 'touch prueba.txt'},
    List<Map<String, dynamic>> suggestions = const [],
  }) => HookEvent(
    name: 'PermissionRequest',
    sessionId: 's1',
    paneId: 't1',
    toolName: tool,
    toolInput: input,
    raw: {'permission_suggestions': suggestions},
  );

  // El diálogo de `permiso_bash` con el comentario de «No» abierto.
  final commentOpen = fixture('permiso_bash')
      .replaceFirst('❯ 1. Yes', '  1. Yes')
      .replaceFirst(
        RegExp(r' +4\. No\b.*'),
        ' ❯ 4. No, and tell Claude what to do differently',
      );

  final questions = [
    {
      'question': '¿Cuál es tu color favorito?',
      'header': 'Color',
      'options': [
        {'label': 'Rojo'},
        {'label': 'Verde'},
        {'label': 'Azul'},
      ],
    },
  ];

  HookEvent ask() => HookEvent(
    name: 'PreToolUse',
    sessionId: 's1',
    paneId: 't1',
    toolName: 'AskUserQuestion',
    toolUseId: 'tu-q',
    toolInput: {'questions': questions},
  );

  Future<Pending> waitPending() async {
    for (var i = 0; i < 200; i++) {
      final open = pendings.forSession('s1');
      if (open.isNotEmpty) return open.single;
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    fail('no se abrió el pendiente');
  }

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 60));

  group('hook que no se retiene (sin app)', () {
    test(
      'permiso: abre un pendiente con el mismo contenido que el retenido',
      () async {
        const sug = {'type': 'addRules', 'behavior': 'allow'};
        router.onEvent(permission(suggestions: [sug]));
        final p = await waitPending();
        expect(p.kind, PendingKind.permission);
        expect(p.toolName, 'Bash');
        expect(p.toolInput['command'], 'touch prueba.txt');
        expect(p.suggestions, [sug]);
        expect(store.info('s1')!.status, SessionStatus.blocked);
        final item = store.itemsOf('s1').whereType<PermissionItem>().single;
        expect(item.requestId, p.requestId);
        expect(item.resolution, isNull);
      },
    );

    test('permitir pulsa 1 y marca la tarjeta', () async {
      router.onEvent(permission());
      final p = await waitPending();
      pendings.respondPermission(p.requestId, allow: true);
      await waitFor(() => term.sent.isNotEmpty);
      await settle();
      expect(term.sent, [
        ['1'],
      ]);
      final item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, Resolution.allowed);
    });

    test('permitir siempre pulsa la opción 2 si hay sugerencias', () async {
      router.onEvent(
        permission(
          suggestions: [
            {'type': 'addRules'},
          ],
        ),
      );
      final p = await waitPending();
      pendings.respondPermission(p.requestId, allow: true, always: true);
      await settle();
      expect(term.sent, [
        ['2'],
      ]);
    });

    test('siempre sin sugerencias se queda en permitir una vez', () async {
      router.onEvent(permission());
      final p = await waitPending();
      pendings.respondPermission(p.requestId, allow: true, always: true);
      await settle();
      expect(term.sent, [
        ['1'],
      ]);
    });

    test('denegar con mensaje: Down hasta «No», Tab, texto y Enter', () async {
      router.onEvent(permission());
      final p = await waitPending();
      term.nextScreens.add(commentOpen);
      pendings.respondPermission(
        p.requestId,
        allow: false,
        message: 'usa otro nombre',
      );
      await settle();
      expect(term.sent, [
        ['Down', 'Down', 'Down', 'Tab'],
        'usa otro nombre',
      ]);
      final item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, Resolution.denied);
    });

    test('denegar sin mensaje pulsa el número de «No»', () async {
      router.onEvent(permission());
      final p = await waitPending();
      pendings.respondPermission(p.requestId, allow: false);
      await settle();
      expect(term.sent, [
        ['4'],
      ]);
    });

    test('«Contestar en el PC» cierra sin pulsar nada', () async {
      router.onEvent(permission());
      final p = await waitPending();
      pendings.release(p.requestId);
      await settle();
      expect(term.sent, isEmpty);
      final item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, Resolution.released);
    });

    test('si el diálogo desaparece (contestado en el PC) se cancela', () async {
      router.onEvent(permission());
      final p = await waitPending();
      term.screen = 'otra cosa';
      await settle();
      expect(pendings.byId(p.requestId), isNull);
      expect(term.sent, isEmpty);
      final item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, Resolution.cancelled);
      expect(store.info('s1')!.status, SessionStatus.working);
    });

    test('UserPromptSubmit cancela el pendiente de terminal', () async {
      router.onEvent(permission());
      final p = await waitPending();
      router.onEvent(
        HookEvent(
          name: 'UserPromptSubmit',
          sessionId: 's1',
          paneId: 't1',
          raw: const {'prompt': 'sigue'},
        ),
      );
      await settle();
      expect(pendings.byId(p.requestId), isNull);
      expect(term.sent, isEmpty);
    });

    test('sin diálogo en pantalla no se abre nada', () async {
      term.screen = '❯ nada que ver';
      router.onEvent(permission());
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(pendings.count, 0);
      expect(store.itemsOf('s1').whereType<PermissionItem>(), isEmpty);
    });

    test('sin terminal (sin herdr) no se hace nada', () async {
      final r2 = HookRouter(
        store: store,
        hub: hub,
        pendings: pendings,
        projectsDir: '/tmp/no-existe',
        hasClients: () => false,
      );
      r2.onEvent(permission());
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(pendings.count, 0);
      r2.dispose();
    });

    test('pregunta: abre el pendiente y la contesta con el número', () async {
      term.screen = fixture('pregunta_simple');
      router.onEvent(ask());
      final p = await waitPending();
      expect(p.kind, PendingKind.question);
      expect(p.questions.single.options.length, 3);
      final item = store.itemsOf('s1').whereType<QuestionItem>().single;
      expect(item.requestId, p.requestId);
      pendings.respondAnswer(p.requestId, {
        '¿Cuál es tu color favorito?': 'Verde',
      });
      await settle();
      expect(term.sent, [
        ['2'],
      ]);
      final done = store.itemsOf('s1').whereType<QuestionItem>().single;
      expect(done.resolution, Resolution.answered);
      expect(done.answers, {'¿Cuál es tu color favorito?': 'Verde'});
    });

    test(
      'plan: abre el pendiente con el texto y aprueba con la opción 2',
      () async {
        term.screen = fixture('plan');
        router.onEvent(
          permission(tool: 'ExitPlanMode', input: {'plan': '# Plan\n1. A'}),
        );
        final p = await waitPending();
        expect(p.kind, PendingKind.plan);
        expect(p.plan, '# Plan\n1. A');
        final item = store.itemsOf('s1').whereType<PlanItem>().single;
        expect(item.requestId, p.requestId);
        pendings.respondPermission(p.requestId, allow: true);
        await settle();
        expect(term.sent, [
          ['2'],
        ]);
        expect(
          store.itemsOf('s1').whereType<PlanItem>().single.resolution,
          Resolution.allowed,
        );
      },
    );

    test('plan sin PermissionRequest: se abre desde su PreToolUse', () async {
      term.screen = fixture('plan');
      router.onEvent(
        HookEvent(
          name: 'PreToolUse',
          sessionId: 's1',
          paneId: 't1',
          toolName: 'ExitPlanMode',
          toolUseId: 'tu-plan',
          toolInput: const {'plan': '# Plan\n1. A'},
        ),
      );
      final p = await waitPending();
      expect(p.kind, PendingKind.plan);
      expect(p.plan, '# Plan\n1. A');
      pendings.respondPermission(p.requestId, allow: true);
      await waitFor(() => term.sent.isNotEmpty);
      await settle();
      expect(term.sent, [
        ['2'],
      ]);
    });

    test(
      'plan con PreToolUse y PermissionRequest: un solo pendiente',
      () async {
        term.screen = fixture('plan');
        router.onEvent(
          HookEvent(
            name: 'PreToolUse',
            sessionId: 's1',
            paneId: 't1',
            toolName: 'ExitPlanMode',
            toolUseId: 'tu-plan',
            toolInput: const {'plan': '# Plan'},
          ),
        );
        router.onEvent(
          permission(tool: 'ExitPlanMode', input: {'plan': '# Plan'}),
        );
        await waitPending();
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(pendings.forSession('s1'), hasLength(1));
        expect(store.itemsOf('s1').whereType<PlanItem>(), hasLength(1));
      },
    );

    test('plan rechazado con feedback: opción 3, texto y Enter', () async {
      term.screen = fixture('plan');
      router.onEvent(
        permission(tool: 'ExitPlanMode', input: {'plan': '# Plan'}),
      );
      final p = await waitPending();
      term.nextScreens.add(
        fixture('plan')
            .replaceFirst('❯ 1.', '  1.')
            .replaceFirst('  3. Tell Claude', '❯ 3. Tell Claude'),
      );
      pendings.respondPermission(
        p.requestId,
        allow: false,
        message: 'Cambia el paso 1',
      );
      await settle();
      expect(term.sent, [
        ['3'],
        'Cambia el paso 1',
      ]);
    });

    test(
      'un diálogo de otro tipo no vale: permiso con pantalla de plan',
      () async {
        term.screen = fixture('plan');
        router.onEvent(permission());
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(pendings.count, 0);
      },
    );
  });

  group('permisos de subagentes en segundo plano', () {
    // Pantalla real: diálogo de un subagente («1 of 3») con el comando en un
    // recuadro de líneas «│». Se cambia el comando para simular la cola.
    String screenFor(String cmd) => fixture(
      'permiso_subagente',
    ).replaceFirst(RegExp(r'( │ .*\n)+'), ' │ $cmd\n');

    HookEvent fromAgent(String cmd) => HookEvent(
      name: 'PermissionRequest',
      sessionId: 's1',
      paneId: 't1',
      toolName: 'Bash',
      toolInput: {'command': cmd},
      agentId: 'a1',
    );

    HookEvent stop() => HookEvent(name: 'Stop', sessionId: 's1', paneId: 't1');

    test('el fixture real se reconoce como diálogo de permiso', () {
      final screen = fixture('permiso_subagente');
      expect(permissionOptions(screen)!.map((o) => o.label), ['Yes', 'No']);
      expect(
        dialogIsFor(
          Pending(
            requestId: 'r',
            sessionId: 's1',
            kind: PendingKind.permission,
            toolName: 'Bash',
            toolInput: const {
              'command':
                  'git reset --hard main -q && git log --oneline -1 && pnpm',
            },
            createdAt: DateTime.now(),
          ),
          screen,
        ),
        isTrue,
      );
    });

    test('el fin de turno de la sesión principal no los cierra', () async {
      term.screen = screenFor('git reset --hard main');
      router.onEvent(fromAgent('git reset --hard main'));
      final p = await waitPending();
      router.onEvent(stop());
      await settle();
      expect(pendings.byId(p.requestId), isNotNull);
      expect(store.info('s1')!.status, SessionStatus.blocked);
      expect(
        store.itemsOf('s1').whereType<PermissionItem>().single.resolution,
        isNull,
      );
    });

    test('el fin de turno sí cierra los de la sesión principal', () async {
      router.onEvent(permission());
      final p = await waitPending();
      router.onEvent(stop());
      await settle();
      expect(pendings.byId(p.requestId), isNull);
      expect(store.info('s1')!.status, SessionStatus.idle);
    });

    test('varios a la vez: se abren de uno en uno, cada uno el suyo', () async {
      term.screen = screenFor('git reset --hard uno');
      term.nextScreens.addAll([
        screenFor('git reset --hard dos'),
        screenFor('git reset --hard tres'),
      ]);
      router.onEvent(fromAgent('git reset --hard uno'));
      router.onEvent(fromAgent('git reset --hard dos'));
      router.onEvent(fromAgent('git reset --hard tres'));
      router.onEvent(stop());

      final first = await waitPending();
      expect(first.toolInput['command'], 'git reset --hard uno');
      pendings.respondPermission(first.requestId, allow: true);
      await settle();

      final second = await waitPending();
      expect(second.toolInput['command'], 'git reset --hard dos');
      pendings.respondPermission(second.requestId, allow: false);
      await settle();

      final third = await waitPending();
      expect(third.toolInput['command'], 'git reset --hard tres');
      expect(term.sent, [
        ['1'],
        ['2'],
      ]);
      expect(store.itemsOf('s1').whereType<PermissionItem>(), hasLength(3));
    });

    test('contestado en el PC: si sale el siguiente, la tarjeta se cierra y '
        'se abre la nueva', () async {
      term.screen = screenFor('git reset --hard uno');
      router.onEvent(fromAgent('git reset --hard uno'));
      router.onEvent(fromAgent('git reset --hard dos'));
      final first = await waitPending();

      term.screen = screenFor('git reset --hard dos');
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(pendings.byId(first.requestId), isNull);
      final second = await waitPending();
      expect(second.toolInput['command'], 'git reset --hard dos');
      expect(term.sent, isEmpty);
    });

    test('no pulsa en un diálogo que ya es de otro permiso', () async {
      term.screen = screenFor('git reset --hard uno');
      router.onEvent(fromAgent('git reset --hard uno'));
      final first = await waitPending();
      term.screen = screenFor('git reset --hard otro');
      pendings.respondPermission(first.requestId, allow: true);
      await settle();
      expect(term.sent, isEmpty);
    });
  });

  group('retenido que se libera', () {
    Future<Pending> hold() async {
      final h = await router.hold(permission());
      expect(h, isNotNull);
      return pendings.forSession('s1').single;
    }

    test(
      'al irse la última app se reabre respaldado por el terminal',
      () async {
        final held = await hold();
        final events = <PendingEvent>[];
        final sub = pendings.events.listen(events.add);
        pendings.releaseAll();
        await settle();
        await sub.cancel();

        // Mismo requestId y misma tarjeta, abierto de nuevo y sin resolver.
        final again = pendings.byId(held.requestId);
        expect(again, isNotNull);
        final item = store.itemsOf('s1').whereType<PermissionItem>().single;
        expect(item.requestId, held.requestId);
        expect(item.resolution, isNull);
        expect(events.whereType<PendingOpened>(), hasLength(1));

        pendings.respondPermission(held.requestId, allow: true);
        await settle();
        expect(term.sent, [
          ['1'],
        ]);
        expect(
          store.itemsOf('s1').whereType<PermissionItem>().single.resolution,
          Resolution.allowed,
        );
      },
    );

    test('ya en el terminal, otra app que entra y sale no lo cierra', () async {
      final held = await hold();
      pendings.releaseAll();
      await settle();
      expect(pendings.byId(held.requestId), isNotNull);

      // Una conexión breve (botón de la notificación) se va sin más.
      pendings.releaseAll();
      await settle();
      expect(pendings.byId(held.requestId), isNotNull);
      expect(
        store.itemsOf('s1').whereType<PermissionItem>().single.resolution,
        isNull,
      );
    });

    test('si el diálogo no sale, la tarjeta queda liberada', () async {
      final held = await hold();
      term.screen = 'nada';
      pendings.releaseAll();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(pendings.byId(held.requestId), isNull);
      expect(
        store.itemsOf('s1').whereType<PermissionItem>().single.resolution,
        Resolution.released,
      );
    });

    test('«Contestar en el PC» explícito no se reabre', () async {
      final held = await hold();
      pendings.release(held.requestId);
      await settle();
      expect(pendings.count, 0);
      expect(
        store.itemsOf('s1').whereType<PermissionItem>().single.resolution,
        Resolution.released,
      );
    });

    test('al expirar la espera también pasa al terminal', () async {
      pendings.timeout = const Duration(milliseconds: 20);
      final held = await hold();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(pendings.byId(held.requestId), isNotNull);
    });
  });

  group('retenido contestado desde la app', () {
    // El fixture enseña el diálogo de `touch prueba2.txt`.
    Future<Pending> hold(String command) async {
      await router.hold(permission(input: {'command': command}));
      return pendings.forSession('s1').single;
    }

    test(
      'si Claude Code ignora el allow del hook, se pulsa en el terminal',
      () async {
        final held = await hold('touch prueba2.txt');
        pendings.respondPermission(held.requestId, allow: true);
        await settle();
        expect(term.sent, [
          ['1'],
        ]);
      },
    );

    test('denegar con el diálogo aún abierto pulsa «No»', () async {
      final held = await hold('touch prueba2.txt');
      pendings.respondPermission(held.requestId, allow: false);
      await settle();
      expect(term.sent, [
        ['4'],
      ]);
    });

    test('si Claude Code aceptó el hook, no se pulsa nada', () async {
      final held = await hold('touch prueba2.txt');
      term.screen = 'nada';
      pendings.respondPermission(held.requestId, allow: true);
      await settle();
      expect(term.sent, isEmpty);
    });

    test('no pulsa en el diálogo de otro permiso', () async {
      final held = await hold('touch prueba.txt');
      pendings.respondPermission(held.requestId, allow: true);
      await settle();
      expect(term.sent, isEmpty);
    });
  });

  group('dialogIsFor', () {
    Pending pending(Map<String, dynamic> input, [String tool = 'Write']) =>
        Pending(
          requestId: 'r',
          sessionId: 's1',
          kind: PendingKind.permission,
          toolName: tool,
          toolInput: input,
          createdAt: DateTime.now(),
        );

    test('Write: reconoce el archivo por su nombre', () {
      final screen = fixture('permiso_write');
      expect(
        dialogIsFor(pending({'file_path': '/tmp/proyecto/hola.txt'}), screen),
        isTrue,
      );
      expect(
        dialogIsFor(pending({'file_path': '/tmp/proyecto/adios.txt'}), screen),
        isFalse,
      );
    });

    test('Bash: no confunde la cabecera de la llamada con el diálogo', () {
      // «touch prueba.txt» sale arriba, en la sesión anterior, no en el recuadro.
      final screen = fixture('permiso_bash');
      expect(
        dialogIsFor(pending({'command': 'touch prueba.txt'}, 'Bash'), screen),
        isFalse,
      );
    });
  });

  group('respuesta que no llega', () {
    test('con el diálogo aún abierto se vuelve a ofrecer', () async {
      router.onEvent(permission());
      final p = await waitPending();
      term.failWith = HerdrException('unavailable', 'sin respuesta');
      pendings.respondPermission(p.requestId, allow: true);
      expect((await waitPending()).requestId, p.requestId);
      var item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, isNull);
      expect(store.info('s1')!.status, SessionStatus.blocked);

      term.failWith = null;
      pendings.respondPermission(p.requestId, allow: true);
      await waitFor(() => term.sent.isNotEmpty);
      await settle();
      expect(term.sent, [
        ['1'],
      ]);
      item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, Resolution.allowed);
    });

    test('sin diálogo, la tarjeta queda como liberada', () async {
      router.onEvent(permission());
      final p = await waitPending();
      term.onQuiet = () => term.screen = '❯ ';
      pendings.respondPermission(p.requestId, allow: true);
      await settle();
      expect(pendings.byId(p.requestId), isNull);
      final item = store.itemsOf('s1').whereType<PermissionItem>().single;
      expect(item.resolution, Resolution.released);
      expect(term.sent, isEmpty);
    });
  });
}
