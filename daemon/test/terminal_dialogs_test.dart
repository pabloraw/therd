import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/terminal_dialogs.dart';
import 'package:therd_protocol/protocol.dart';

import 'support.dart';

/// Pantallas reales de Claude Code 2.1.x. Las `_2_1_358`, leídas con
/// `terminal.read` de herdr-core.
String fixture(String name) =>
    File('test/fixtures/$name.txt').readAsStringSync();

const _color = QuestionSpec(
  question: '¿Cuál es tu color favorito?',
  header: 'Color',
  options: [
    QuestionOption(label: 'Rojo'),
    QuestionOption(label: 'Verde'),
    QuestionOption(label: 'Azul'),
  ],
);
const _animal = QuestionSpec(
  question: '¿Qué animal prefieres?',
  options: [
    QuestionOption(label: 'Perro'),
    QuestionOption(label: 'Gato'),
  ],
);
const _pizza = QuestionSpec(
  question: '¿Qué ingredientes quieres en tu pizza?',
  multiSelect: true,
  options: [
    QuestionOption(label: 'Queso'),
    QuestionOption(label: 'Jamón'),
    QuestionOption(label: 'Piña'),
  ],
);

const _frutas = QuestionSpec(
  question: '¿Qué frutas?',
  multiSelect: true,
  options: [
    QuestionOption(label: 'Pera'),
    QuestionOption(label: 'Uva'),
    QuestionOption(label: 'Kiwi'),
  ],
);
const _colorNuevo = QuestionSpec(
  question: '¿Qué color?',
  options: [
    QuestionOption(label: 'Rojo'),
    QuestionOption(label: 'Azul'),
  ],
);

/// [screen] con el cursor movido de su fila a la que contiene [row].
String cursorAt(String screen, String row) {
  final lines = screen.split('\n');
  final from = lines.lastIndexWhere(
    (l) => RegExp(r'^\s*❯\s*(\d+\.|Submit)').hasMatch(l),
  );
  lines[from] = lines[from].replaceFirst('❯', ' ');
  final to = lines.lastIndexWhere((l) => l.contains(row));
  final at = lines[to].indexOf(row);
  lines[to] = '${lines[to].substring(0, at - 2)}❯ ${lines[to].substring(at)}';
  return lines.join('\n');
}

/// El diálogo de [screen] con el comentario de la opción [n] («No») abierto.
String commentOpen(String screen, int n) =>
    cursorAt(screen, '$n. No').replaceFirst(
      RegExp('❯ $n\\. No\\b.*'),
      '❯ $n. No, and tell Claude what to do differently',
    );

void main() {
  group('detección', () {
    test('permiso de Bash', () {
      final o = permissionOptions(fixture('permiso_bash'))!;
      expect(o.map((e) => e.number), [1, 2, 3, 4]);
      expect(o.first.label, 'Yes');
      expect(o.last.label, 'No');
      expect(
        dialogShown(DialogKind.permission, fixture('permiso_bash')),
        isTrue,
      );
    });

    test('permiso de Bash en 2.1.352: pie en minúsculas y en otro orden', () {
      // «tab to amend · ctrl+x r to report unwanted prompt · esc to cancel».
      final screen = fixture('permiso_bash_2_1_352');
      final o = permissionOptions(screen)!;
      expect(o.map((e) => e.label), ['Yes', 'No']);
      for (final k in DialogKind.values) {
        expect(dialogShown(k, screen), k == DialogKind.permission);
      }
    });

    test('pregunta con el pie nuevo en minúsculas', () {
      const screen = '''
 ¿Cuál es tu color favorito?
 ❯ 1. Rojo
   2. Verde
   3. Chat about this

 enter to select · tab/arrow keys to navigate · esc to cancel
''';
      expect(questionDialogShown(screen), isTrue);
    });

    test('permiso de escritura, con «No» en la opción 3', () {
      final o = permissionOptions(fixture('permiso_write'))!;
      expect(o.map((e) => e.number), [1, 2, 3]);
      expect(o.last.label, 'No');
    });

    test('plan', () {
      final o = planOptions(fixture('plan'))!;
      expect(o.map((e) => e.number), [1, 2, 3]);
      expect(o[2].label, 'Tell Claude what to change');
      expect(dialogShown(DialogKind.plan, fixture('plan')), isTrue);
    });

    test('preguntas: simple, varias, revisión y multiSelect', () {
      for (final f in [
        'pregunta_simple',
        'pregunta_multiple',
        'pregunta_multiple_revision',
        'pregunta_multiselect',
      ]) {
        expect(questionDialogShown(fixture(f)), isTrue, reason: f);
      }
    });

    test('cada diálogo solo se reconoce como el suyo', () {
      final kinds = {
        'permiso_bash': DialogKind.permission,
        'permiso_write': DialogKind.permission,
        'plan': DialogKind.plan,
        'pregunta_simple': DialogKind.question,
        'pregunta_multiple': DialogKind.question,
        'pregunta_multiple_revision': DialogKind.question,
        'pregunta_multiselect': DialogKind.question,
      };
      for (final f in kinds.entries) {
        for (final k in DialogKind.values) {
          expect(
            dialogShown(k, fixture(f.key)),
            k == f.value,
            reason: '${f.key} como ${k.name}',
          );
        }
      }
    });

    test('2.1.358: permisos, plan y preguntas, cada uno el suyo', () {
      final kinds = {
        'permiso_bash': DialogKind.permission,
        'permiso_python': DialogKind.permission,
        'permiso_comentario': DialogKind.permission,
        'plan': DialogKind.plan,
        'pregunta_simple': DialogKind.question,
        'pregunta_multiselect': DialogKind.question,
        'pregunta_multiselect_marcada': DialogKind.question,
        'pregunta_multiselect_enviada': null,
      };
      for (final f in kinds.entries) {
        for (final k in DialogKind.values) {
          expect(
            dialogShown(k, fixture('${f.key}_2_1_358')),
            k == f.value,
            reason: '${f.key} como ${k.name}',
          );
        }
      }
    });

    test('el pie nuevo con texto libre no basta en otro menú', () {
      const menu = '''
 Select model
 ❯ 1. Default
   2. Opus

 ↑/↓ to navigate · enter to select · esc to cancel
''';
      expect(questionDialogShown(menu), isFalse);
    });

    test('una pantalla sin diálogo no se reconoce', () {
      const idle = '❯ hola\n\n● Hecho.\n\n  ⏸ manual mode on';
      for (final k in DialogKind.values) {
        expect(dialogShown(k, idle), isFalse);
      }
    });

    test('con las líneas partidas por el ancho del terminal', () {
      const wrapped = '''
 Claude has written up a plan and is ready to execute. Would you
 like to
 proceed?

 ❯ 1. Yes, and use auto mode
   2. Yes, manually approve edits
   3. Tell Claude
 what to change
''';
      // El ancla parte en varias líneas: se tolera al compararlo plano.
      expect(flatten(wrapped).contains('Would you like to proceed?'), isTrue);
    });
  });

  group('teclas de permiso', () {
    late FakeTerminal t;
    setUp(() => t = FakeTerminal(fixture('permiso_bash')));

    test('permitir pulsa 1', () async {
      expect(
        await answerPermissionDialog(t, 'p', allow: true, pause: Duration.zero),
        isTrue,
      );
      expect(t.sent, [
        ['1'],
      ]);
    });

    test('permitir siempre pulsa la opción «Yes, and always»', () async {
      await answerPermissionDialog(
        t,
        'p',
        allow: true,
        always: true,
        pause: Duration.zero,
      );
      expect(t.sent, [
        ['2'],
      ]);
    });

    test('siempre no elige cambiar a modo auto', () async {
      t.screen = '''
 Do you want to proceed?
 ❯ 1. Yes
   2. Yes, and switch to auto mode · auto mode handles these prompts for you
   3. No

 Esc to cancel · Tab to amend
''';
      await answerPermissionDialog(
        t,
        'p',
        allow: true,
        always: true,
        pause: Duration.zero,
      );
      expect(t.sent, [
        ['1'],
      ]);
    });

    test('denegar sin mensaje pulsa el número de «No»', () async {
      await answerPermissionDialog(t, 'p', allow: false, pause: Duration.zero);
      expect(t.sent, [
        ['4'],
      ]);
    });

    test('denegar con mensaje: Down hasta «No», Tab y texto', () async {
      t.nextScreens.add(commentOpen(t.screen, 4));
      final ok = await answerPermissionDialog(
        t,
        'p',
        allow: false,
        message: 'usa otro\nnombre',
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['Down', 'Down', 'Down', 'Tab'],
        'usa otro nombre',
      ]);
    });

    test('2.1.358: con la fila «No» abierta manda el comentario', () async {
      t.screen = fixture('permiso_python_2_1_358');
      t.nextScreens.add(fixture('permiso_comentario_2_1_358'));
      final ok = await answerPermissionDialog(
        t,
        'p',
        allow: false,
        message: 'mejor no',
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['Down', 'Down', 'Down', 'Tab'],
        'mejor no',
      ]);
    });

    test('si el cursor no queda en la fila «No» abierta, no manda el texto '
        '(su Enter aprobaría)', () async {
      // Sigue en «Yes»; o está en «No» pero sin abrir el comentario.
      final closed = cursorAt(t.screen, '4. No');
      for (final after in [fixture('permiso_bash'), closed]) {
        final term = FakeTerminal(fixture('permiso_bash'))
          ..nextScreens.add(after);
        final ok = await answerPermissionDialog(
          term,
          'p',
          allow: false,
          message: 'no',
          pause: Duration.zero,
        );
        expect(ok, isFalse);
        expect(term.sent, [
          ['Down', 'Down', 'Down', 'Tab'],
        ]);
      }
    });

    test(
      '2.1.352: denegar con mensaje baja a «No» y comenta con Tab',
      () async {
        t.screen = fixture('permiso_bash_2_1_352');
        t.nextScreens.add(commentOpen(t.screen, 2));
        await answerPermissionDialog(
          t,
          'p',
          allow: false,
          message: 'todavía no',
          pause: Duration.zero,
        );
        expect(t.sent, [
          ['Down', 'Tab'],
          'todavía no',
        ]);
      },
    );

    test('con «No» en la opción 3 baja dos veces', () async {
      t.screen = fixture('permiso_write');
      t.nextScreens.add(commentOpen(t.screen, 3));
      await answerPermissionDialog(
        t,
        'p',
        allow: false,
        message: 'no',
        pause: Duration.zero,
      );
      expect(t.sent.first, ['Down', 'Down', 'Tab']);
    });

    test('sin diálogo en pantalla no pulsa nada', () async {
      t.screen = 'nada';
      expect(
        await answerPermissionDialog(t, 'p', allow: true, pause: Duration.zero),
        isFalse,
      );
      expect(t.sent, isEmpty);
    });
  });

  group('teclas del plan', () {
    late FakeTerminal t;
    setUp(() => t = FakeTerminal(fixture('plan')));

    test('aprobar elige «manually approve edits»', () async {
      await answerPlanDialog(t, 'p', allow: true, pause: Duration.zero);
      expect(t.sent, [
        ['2'],
      ]);
    });

    test('aprobar siempre elige la primera (modo auto)', () async {
      await answerPlanDialog(
        t,
        'p',
        allow: true,
        always: true,
        pause: Duration.zero,
      );
      expect(t.sent, [
        ['1'],
      ]);
    });

    test('rechazar sin mensaje es Escape', () async {
      await answerPlanDialog(t, 'p', allow: false, pause: Duration.zero);
      expect(t.sent, [
        ['Escape'],
      ]);
    });

    test('rechazar con mensaje: opción 3 y texto', () async {
      t.nextScreens.add(cursorAt(t.screen, '3. Tell Claude'));
      await answerPlanDialog(
        t,
        'p',
        allow: false,
        message: 'Cambia el paso 1',
        pause: Duration.zero,
      );
      expect(t.sent, [
        ['3'],
        'Cambia el paso 1',
      ]);
    });

    test('2.1.358: opción 3 y texto', () async {
      t.screen = fixture('plan_2_1_358');
      t.nextScreens.add(cursorAt(t.screen, '3. Tell Claude'));
      final ok = await answerPlanDialog(
        t,
        'p',
        allow: false,
        message: 'otro nombre',
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['3'],
        'otro nombre',
      ]);
    });

    test('si el cursor no llega a la opción 3, no manda el texto', () async {
      final ok = await answerPlanDialog(
        t,
        'p',
        allow: false,
        message: 'otro nombre',
        pause: Duration.zero,
      );
      expect(ok, isFalse);
      expect(t.sent, [
        ['3'],
      ]);
    });
  });

  group('teclas de preguntas', () {
    test('una pregunta, una opción: solo el número', () async {
      final t = FakeTerminal(fixture('pregunta_simple'));
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_color],
        {_color.question: 'Verde'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['2'],
      ]);
    });

    test('texto libre «Other»: número de «Type something» y texto', () async {
      final screen = fixture('pregunta_simple');
      final t = FakeTerminal(screen)
        ..nextScreens.add(cursorAt(screen, '4. Type something'));
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_color],
        {_color.question: 'naranja'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['4'],
        'naranja',
      ]);
    });

    test('2.1.358: texto libre en «Type something else»', () async {
      final screen = fixture('pregunta_simple_2_1_358');
      final t = FakeTerminal(screen)
        ..nextScreens.add(cursorAt(screen, '3. Type something else'));
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_colorNuevo],
        {_colorNuevo.question: 'Verde ñu'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['3'],
        'Verde ñu',
      ]);
    });

    test('texto libre sin el cursor en su fila: no lo manda', () async {
      final t = FakeTerminal(fixture('pregunta_simple'));
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_color],
        {_color.question: 'naranja'},
        pause: Duration.zero,
      );
      expect(ok, isFalse);
      expect(t.sent, [
        ['4'],
      ]);
    });

    test('varias preguntas: un número por pregunta y Submit', () async {
      final t = FakeTerminal(fixture('pregunta_multiple'))
        ..nextScreens.addAll([
          fixture('pregunta_multiple'),
          fixture('pregunta_multiple_revision'),
        ]);
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_color, _animal],
        {_color.question: 'Rojo', _animal.question: 'Gato'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['1'],
        ['2'],
        ['1'],
      ]);
    });

    test('multiSelect: casillas, Flecha derecha y Submit', () async {
      final screen = fixture('pregunta_multiselect');
      final t = FakeTerminal(screen)
        ..nextScreens.addAll([
          screen,
          screen,
          fixture('pregunta_multiple_revision'),
        ]);
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_pizza],
        {_pizza.question: 'Queso, Piña'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['1'],
        ['3'],
        ['Right'],
        ['1'],
      ]);
    });

    test('multiSelect sin revisión: no se pulsa el «1» final', () async {
      final screen = fixture('pregunta_multiselect');
      final t = FakeTerminal(screen)..nextScreens.addAll([screen, '❯ ']);
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_pizza],
        {_pizza.question: 'Queso'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['1'],
        ['Right'],
      ]);
    });

    test(
      '2.1.358: una multiSelect sin texto libre: Enter en «Submit»',
      () async {
        final start = fixture('pregunta_multiselect_2_1_358');
        final t = FakeTerminal(start)
          ..nextScreens.addAll([
            start,
            start,
            fixture('pregunta_multiselect_submit_2_1_358'),
            fixture('pregunta_multiselect_enviada_2_1_358'),
          ]);
        final ok = await answerQuestionDialog(
          t,
          'p',
          [_frutas],
          {_frutas.question: 'Pera, Kiwi'},
          pause: Duration.zero,
        );
        expect(ok, isTrue);
        expect(t.sent, [
          ['1'],
          ['3'],
          ['Right'],
          ['Enter'],
        ]);
      },
    );

    test('2.1.358: la revisión nueva acaba en «1»', () async {
      final start = fixture('pregunta_multiselect_2_1_358');
      final review = fixture('pregunta_revision_2_1_358');
      expect(questionDialogShown(review), isTrue);
      expect(permissionOptions(review), isNull);
      final t = FakeTerminal(start)
        ..nextScreens.addAll([start, start, start, review, '❯ ']);
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_frutas, _frutas],
        {_frutas.question: 'Pera'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent.last, ['1']);
      expect(t.sent, isNot(contains(equals(['Enter']))));
    });

    test('multiSelect que se queda en la pregunta: false', () async {
      final t = FakeTerminal(fixture('pregunta_multiselect'));
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_pizza],
        {_pizza.question: 'Queso'},
        pause: Duration.zero,
      );
      expect(ok, isFalse);
      expect(t.sent, [
        ['1'],
        ['Right'],
      ]);
    });

    test('2.1.358: texto libre en multiSelect: casillas, «Type something», '
        'bajar, texto y Enter en «Submit»', () async {
      final start = fixture('pregunta_multiselect_2_1_358');
      final done = fixture('pregunta_multiselect_marcada_2_1_358');
      final onFree = cursorAt(
        start.replaceFirst('4. [ ]', '4. [✔]'),
        '4. [✔] Type something',
      );
      final t = FakeTerminal(start)
        ..nextScreens.addAll([
          start,
          start,
          onFree,
          done,
          fixture('pregunta_multiselect_enviada_2_1_358'),
        ]);
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_frutas],
        {_frutas.question: 'Pera, Mango ñu: ¿sí?'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['1'],
        ['4'],
        ['Down', 'Down', 'Down'],
        'Mango ñu: ¿sí?',
        ['Enter'],
      ]);
    });

    test('multiSelect con texto libre y revisión: acaba en «1»', () async {
      final start = fixture('pregunta_multiselect');
      final onFree = cursorAt(start, '4. [ ] Type something');
      final t = FakeTerminal(start)
        ..nextScreens.addAll([
          start,
          onFree,
          cursorAt(start, 'Submit'),
          fixture('pregunta_multiple_revision'),
        ]);
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_pizza],
        {_pizza.question: 'Atún'},
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, [
        ['4'],
        ['Down', 'Down', 'Down'],
        'Atún',
        ['Enter'],
        ['1'],
      ]);
    });

    test('sin diálogo en pantalla no pulsa nada', () async {
      final t = FakeTerminal('nada');
      final ok = await answerQuestionDialog(
        t,
        'p',
        [_color],
        {_color.question: 'Rojo'},
        pause: Duration.zero,
      );
      expect(ok, isFalse);
      expect(t.sent, isEmpty);
    });
  });

  group('la persona en el PC', () {
    test('contesta mientras se la espera: no se pulsa nada', () async {
      final t = FakeTerminal(fixture('permiso_bash'));
      t.onQuiet = () => t.screen = fixture('permiso_write');
      final ok = await answerPermissionDialog(
        t,
        'p',
        allow: true,
        expect: (s) => s.contains('touch prueba2.txt\n╌'),
        pause: Duration.zero,
      );
      expect(ok, isFalse);
      expect(t.sent, isEmpty);
    });

    test('mueve el cursor antes del texto: no se manda', () async {
      final screen = fixture('permiso_bash');
      final open = commentOpen(screen, 4);
      final t = FakeTerminal(screen)..nextScreens.add(open);
      var waits = 0;
      // La segunda espera es la de justo antes del texto.
      t.onQuiet = () {
        if (++waits == 2) t.screen = screen;
      };
      final ok = await answerPermissionDialog(
        t,
        'p',
        allow: false,
        message: 'no',
        pause: Duration.zero,
      );
      expect(ok, isFalse);
      expect(t.sent, [
        ['Down', 'Down', 'Down', 'Tab'],
      ]);
    });

    test('con el comentario ya abierto no se repiten teclas', () async {
      final t = FakeTerminal(commentOpen(fixture('permiso_bash'), 4));
      final ok = await answerPermissionDialog(
        t,
        'p',
        allow: false,
        message: 'no',
        pause: Duration.zero,
      );
      expect(ok, isTrue);
      expect(t.sent, ['no']);
    });

    test('las frases de la revisión citadas en la conversación no cuentan', () {
      const quoted =
          '● La pantalla dice «Review your answers» y «Submit answers».\n'
          '───────────\n❯ \n───────────\n';
      expect(questionDialogShown(quoted), isFalse);
      expect(questionDialogShown('$quoted${fixture('permiso_bash')}'), isFalse);
      expect(
        questionDialogShown(fixture('pregunta_multiple_revision')),
        isTrue,
      );
    });
  });
}
