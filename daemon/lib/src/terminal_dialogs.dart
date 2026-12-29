import 'dart:async';

import 'package:path/path.dart' as p_path;
import 'package:therd_protocol/protocol.dart';

import 'herdr_client.dart';

/// Diálogos de Claude Code que se pueden contestar pulsando teclas.
///
/// Textos y teclas sacados de Claude Code 2.1.x real (capturas en
/// `test/fixtures/`). Reglas que se comprobaron:
/// - Pulsar el número de una opción la elige al instante (en las preguntas
///   multiSelect solo la marca o desmarca).
/// - En un permiso, `Tab` sobre una opción abre el campo de comentario de esa
///   opción; con el texto y `Enter` se manda como feedback.
/// - El texto se manda con `submitText`, que lo pega y pulsa `Enter`. Antes se
///   comprueba que el cursor está en la fila que lo espera: en cualquier otra,
///   ese `Enter` la elegiría (y en un permiso lo aprobaría).
/// - Los números cambian según el diálogo («Yes, and switch to auto mode» solo
///   aparece a veces), así que se leen de la pantalla y no se fijan.
enum DialogKind { permission, question, plan }

/// Opción numerada de un diálogo.
class DialogOption {
  const DialogOption(this.number, this.label);
  final int number;
  final String label;

  @override
  String toString() => '$number. $label';
}

final _optionLine = RegExp(r'^\s*(?:[❯>]\s*)?(\d+)\.\s+(\S.*)$');

/// El terminal parte las líneas largas: para comparar textos se colapsan los
/// espacios, saltos incluidos.
String flatten(String screen) => screen.replaceAll(RegExp(r'\s+'), ' ');

/// Opciones numeradas que siguen a la última línea que empieza por [anchor].
/// Null si no hay ancla o no hay opciones.
List<DialogOption>? _optionsAfter(String screen, Pattern anchor) {
  final lines = screen.split('\n');
  var start = -1;
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].trimLeft().startsWith(anchor)) start = i;
  }
  if (start < 0) return null;
  final out = <DialogOption>[];
  for (var i = start + 1; i < lines.length; i++) {
    final m = _optionLine.firstMatch(lines[i]);
    if (m == null) continue;
    final n = int.parse(m.group(1)!);
    // Las opciones van numeradas desde 1 sin saltos.
    if (n != out.length + 1) break;
    out.add(DialogOption(n, m.group(2)!.trim()));
  }
  return out.isEmpty ? null : out;
}

/// Pie de los diálogos: «Esc to cancel · Tab to amend» hasta 2.1.34x y
/// «tab to amend · … · esc to cancel» desde 2.1.352. Sin distinguir
/// mayúsculas, para no depender del orden ni del caso.
final _escFooter = RegExp(r'esc to cancel', caseSensitive: false);

bool _hasEscFooter(String flat) => _escFooter.hasMatch(flat);

/// Opciones del diálogo de permiso («Do you want to proceed?», «Do you want
/// to create X?»...). Null si la pantalla no es uno.
List<DialogOption>? permissionOptions(String screen) {
  if (!_hasEscFooter(flatten(screen))) return null;
  final opts = _optionsAfter(screen, RegExp(r'Do you want to\b'));
  if (opts == null || !opts.first.label.startsWith('Yes')) return null;
  if (!opts.any((o) => o.label.startsWith('No'))) return null;
  return opts;
}

/// Opciones del diálogo del plan (`ExitPlanMode`).
List<DialogOption>? planOptions(String screen) {
  final flat = flatten(screen);
  if (!flat.contains('Would you like to proceed?') ||
      !flat.contains('Tell Claude what to change')) {
    return null;
  }
  return _optionsAfter(screen, RegExp(r'.*Would you like to proceed\?')) ??
      _optionsAfter(screen, RegExp(r'Claude has written up a plan'));
}

/// Diálogo de `AskUserQuestion`: la pregunta en curso o la revisión final.
bool questionDialogShown(String screen) {
  // La revisión final no lleva el pie «Esc to cancel».
  if (_reviewShown(screen)) return true;
  final flat = flatten(screen);
  if (!_hasEscFooter(flat)) return false;
  // Hasta 2.1.35x las preguntas llevaban «Chat about this».
  return flat.contains('Chat about this') || _navigableQuestion(screen);
}

/// Pestañas de la revisión desde 2.1.358, que ya no lleva «Review your
/// answers»: «Ask  Talla ✔   Extras ✔   Submit».
final _reviewTabs = RegExp(r'^\s*Ask\s.*\sSubmit\s*$', multiLine: true);

/// La revisión tiene que ser lo último de la pantalla: esas frases citadas en
/// la conversación no cuentan, que el «1» acabaría en el prompt o aprobando
/// otro permiso.
bool _reviewShown(String screen) {
  if (!flatten(screen).contains('Review your answers') &&
      !_reviewTabs.hasMatch(screen)) {
    return false;
  }
  final lines = [
    for (final l in screen.split('\n'))
      if (l.trim().isNotEmpty) l,
  ];
  // Por si lleva pie, como las preguntas.
  while (lines.isNotEmpty &&
      (_hasEscFooter(lines.last) || lines.last.contains('to navigate'))) {
    lines.removeLast();
  }
  return lines.length >= 2 &&
      RegExp(r'^\s*(?:[❯>]\s*)?2\.\s+Cancel\s*$').hasMatch(lines.last) &&
      RegExp(
        r'^\s*(?:[❯>]\s*)?1\.\s+Submit answers\s*$',
      ).hasMatch(lines[lines.length - 2]);
}

/// Pie de las preguntas desde 2.1.358: «↑/↓ to navigate · enter to select ·
/// esc to cancel» (en multiSelect, «space to toggle» o «enter to confirm»).
final _questionFooter = RegExp(
  r'to navigate\b.*(enter to select|space to toggle|enter to confirm)|'
  r'(enter to select|space to toggle|enter to confirm)\b.*to navigate',
  caseSensitive: false,
);

/// Cabecera «Ask · …», la fila de texto libre o una casilla: sin alguna de
/// ellas, ese pie podría ser de otro menú de Claude Code.
final _questionMark = RegExp(
  r'^\s*Ask · |^\s*(?:[❯>]\s*)?\d+\.\s+(?:\[.\]|Type something)',
  multiLine: true,
);

bool _navigableQuestion(String screen) {
  final lines = screen.split('\n').where((l) => l.trim().isNotEmpty).toList();
  // Solo el final: el pie se parte si el terminal es estrecho.
  final tail = lines.skip(lines.length > 3 ? lines.length - 3 : 0).join('\n');
  return _questionFooter.hasMatch(flatten(tail)) &&
      _questionMark.hasMatch(screen);
}

/// ¿El diálogo de la pantalla es el de [p]? Sirve para no pulsar teclas en
/// otro permiso que salió detrás (dos Bash en paralelo, por ejemplo). Se
/// busca, dentro del recuadro del diálogo (lo que sigue a la última línea de
/// `─`), el principio de algún texto del input: el comando, o el nombre del
/// archivo de una ruta. El plan no se comprueba: solo puede haber uno.
bool dialogIsFor(Pending p, String screen) {
  if (p.kind == PendingKind.plan) return true;
  final lines = screen.split('\n');
  final top = lines.lastIndexWhere(
    (l) => RegExp(r'^\s*─{10,}\s*$').hasMatch(l),
  );
  if (top < 0) return false;
  final box = _plain(lines.skip(top + 1).join('\n'));
  for (final v in p.toolInput.values) {
    if (v is! String) continue;
    final s = _plain(v);
    if (s.length >= 4 && box.contains(s.length > 40 ? s.substring(0, 40) : s)) {
      return true;
    }
    // Write y Edit enseñan la ruta relativa o solo el nombre.
    if (v.startsWith('/')) {
      final name = p_path.basename(v);
      if (name.length >= 3 && box.contains(name)) return true;
    }
  }
  return false;
}

/// Texto sin los bordes del recuadro y con los espacios colapsados.
String _plain(String s) => flatten(s.replaceAll(RegExp('[│╌]'), ' ')).trim();

bool dialogShown(DialogKind kind, String screen) => switch (kind) {
  DialogKind.permission => permissionOptions(screen) != null,
  DialogKind.plan => planOptions(screen) != null,
  DialogKind.question => questionDialogShown(screen),
};

String _oneLine(String s) => s.replaceAll(RegExp(r'\s*\n\s*'), ' ').trim();

/// Fila con el cursor: una opción numerada o el botón de una multiSelect.
final _cursorRow = RegExp(r'^\s*❯\s*(\d+\.\s.*|Submit\b.*|Next\b.*)$');

/// La última de la pantalla, sin el cursor.
String? _cursorLine(String screen) {
  String? out;
  for (final line in screen.split('\n')) {
    out = _cursorRow.firstMatch(line)?.group(1)?.trimRight() ?? out;
  }
  return out;
}

/// Veces que se mira la pantalla esperando a que Claude Code repinte.
const _repaintAttempts = 5;

/// Espera a que el cursor quede en una fila que case con [row]. False si no
/// llega: entonces no se puede mandar texto ni `Enter`.
Future<bool> _awaitCursor(
  TerminalIo io,
  String pane,
  RegExp row,
  Duration pause,
) async {
  for (var i = 0; i < _repaintAttempts; i++) {
    await Future<void>.delayed(pause);
    final line = _cursorLine(await io.readVisible(pane));
    if (line != null && row.hasMatch(line)) return true;
  }
  return false;
}

/// [_awaitCursor] y, sin nadie tecleando, comprobar otra vez: mientras se
/// esperaba la persona puede haber movido el cursor o contestado.
Future<bool> _settledCursor(
  TerminalIo io,
  String pane,
  RegExp row,
  Duration pause, [
  bool Function(String screen)? expect,
]) async {
  if (!await _awaitCursor(io, pane, row, pause)) return false;
  await io.awaitQuiet(pane);
  final screen = await io.readVisible(pane);
  final line = _cursorLine(screen);
  return line != null &&
      row.hasMatch(line) &&
      (expect == null || expect(screen));
}

/// El campo de texto de una opción: con el cursor en él, un número se escribe.
final _textRow = RegExp(r'^\d+\.\s+(No, and tell Claude|Tell Claude)');

/// Teclas para contestar un permiso. Devuelve false (sin pulsar nada) si el
/// diálogo ya no está en pantalla, y también si al denegar con mensaje no se
/// llega a ver abierta la fila «No»: el texto no se manda.
///
/// - Permitir: la primera opción («Yes»).
/// - Permitir siempre: la primera opción «Yes, and ...» que no sea cambiar a
///   modo auto; si no existe, se permite solo esta vez.
/// - Denegar: la opción «No»; con mensaje, `Tab` sobre ella y el texto.
Future<bool> answerPermissionDialog(
  TerminalIo io,
  String pane, {
  required bool allow,
  bool always = false,
  String? message,
  bool Function(String screen)? expect,
  Duration pause = const Duration(milliseconds: 150),
}) async {
  await io.awaitQuiet(pane);
  final screen = await io.readVisible(pane);
  final opts = permissionOptions(screen);
  if (opts == null || (expect != null && !expect(screen))) return false;
  final cursor = _cursorLine(screen) ?? '';
  final typing = _textRow.hasMatch(cursor);
  if (allow) {
    if (typing) return false;
    var target = opts.first;
    if (always) {
      target = opts
          .skip(1)
          .firstWhere(
            (o) => o.label.startsWith('Yes') && !o.label.contains('auto mode'),
            orElse: () => opts.first,
          );
    }
    await io.sendKeys(pane, ['${target.number}']);
    return true;
  }
  final no = opts.lastWhere((o) => o.label.startsWith('No'));
  final text = _oneLine(message ?? '');
  if (text.isEmpty) {
    if (typing) return false;
    await io.sendKeys(pane, ['${no.number}']);
    return true;
  }
  final open = RegExp('^${no.number}\\.\\s+No, and tell Claude');
  // El cursor suele estar en la primera opción: se baja hasta «No» y `Tab`
  // abre el comentario. De un intento anterior puede haber quedado ya abierto.
  if (!open.hasMatch(cursor)) {
    final at = int.tryParse(cursor.split('.').first) ?? 1;
    await io.sendKeys(pane, [
      for (var i = at; i < no.number; i++) 'Down',
      for (var i = at; i > no.number; i--) 'Up',
      'Tab',
    ]);
  }
  if (!await _settledCursor(io, pane, open, pause, expect)) return false;
  await io.submitText(pane, text);
  return true;
}

/// Teclas para contestar el diálogo del plan.
///
/// - Aprobar: «Yes, manually approve edits» (la conducta de un allow por
///   hook, que no cambia el modo); «Yes, and use auto mode» si pides
///   «siempre».
/// - Rechazar: `Escape`; con mensaje, la opción «Tell Claude what to change»
///   y el texto.
///
/// Devuelve false si el diálogo ya no está o si, con mensaje, el cursor no
/// queda en esa opción.
Future<bool> answerPlanDialog(
  TerminalIo io,
  String pane, {
  required bool allow,
  bool always = false,
  String? message,
  Duration pause = const Duration(milliseconds: 150),
}) async {
  await io.awaitQuiet(pane);
  final screen = await io.readVisible(pane);
  final opts = planOptions(screen);
  if (opts == null) return false;
  final cursor = _cursorLine(screen) ?? '';
  if (allow) {
    if (_textRow.hasMatch(cursor)) return false;
    final manual = opts.where((o) => o.label.contains('manually approve'));
    final target = always || manual.isEmpty ? opts.first : manual.first;
    await io.sendKeys(pane, ['${target.number}']);
    return true;
  }
  final text = _oneLine(message ?? '');
  if (text.isEmpty) {
    await io.sendKeys(pane, ['Escape']);
    return true;
  }
  final feedback = opts.firstWhere(
    (o) => o.label.startsWith('Tell Claude'),
    orElse: () => opts.last,
  );
  final row = RegExp('^${feedback.number}\\.\\s+Tell Claude');
  if (!row.hasMatch(cursor)) {
    await io.sendKeys(pane, ['${feedback.number}']);
  }
  if (!await _settledCursor(io, pane, row, pause)) return false;
  await io.submitText(pane, text);
  return true;
}

/// Cómo se contesta una pregunta: opciones marcadas (índices desde 1) y,
/// si hay, texto libre («Type something»). Fuera de multiSelect va una cosa
/// u otra.
class _Choice {
  const _Choice(this.picks, [this.other]);
  final List<int> picks;
  final String? other;
}

_Choice? _choiceFor(QuestionSpec q, String? answer) {
  if (answer == null || answer.trim().isEmpty) return null;
  final labels = [for (final o in q.options) o.label];
  final direct = labels.indexOf(answer);
  if (direct >= 0) return _Choice([direct + 1]);
  if (q.multiSelect) {
    // La app junta las marcadas, en el orden de las opciones, con «, » y deja
    // el texto libre al final: lo que sigue a la última opción reconocida es
    // el texto.
    final parts = answer.split(', ');
    final picks = <int>[];
    var next = 0;
    while (next < parts.length) {
      final i = labels.indexOf(parts[next]);
      if (i < 0 || (picks.isNotEmpty && i + 1 <= picks.last)) break;
      picks.add(i + 1);
      next++;
    }
    final rest = parts.sublist(next).join(', ');
    return _Choice(picks, rest.trim().isEmpty ? null : _oneLine(rest));
  }
  return _Choice(const [], _oneLine(answer));
}

/// ¿Se puede contestar esta pregunta por teclas con esas respuestas?
bool canAnswerByKeys(List<QuestionSpec> qs, Map<String, String> answers) {
  if (qs.isEmpty) return false;
  for (final q in qs) {
    if (_choiceFor(q, answers[q.question]) == null) return false;
  }
  return true;
}

/// Teclas para contestar un `AskUserQuestion`. En orden, por pregunta:
/// - una opción: su número (elige y pasa a la siguiente pregunta);
/// - texto libre: el número de «Type something» y el texto;
/// - multiSelect: el número de cada casilla y `Flecha derecha` para pasar;
///   con texto libre se marca «Type something» con su número, se baja hasta
///   ella, se escribe (el `Enter` deja el cursor en «Submit») y `Enter`.
/// La pantalla de revisión no siempre sale (con una sola pregunta multiSelect,
/// «Submit» envía sin ella): su «Submit answers» se pulsa solo si aparece.
///
/// Devuelve false, sin pulsar nada, si el diálogo ya no está o si alguna
/// respuesta no se puede dar por teclas (vacía); y también, a medias, si el
/// cursor no queda donde toca antes de escribir.
Future<bool> answerQuestionDialog(
  TerminalIo io,
  String pane,
  List<QuestionSpec> qs,
  Map<String, String> answers, {
  Duration pause = const Duration(milliseconds: 150),
}) async {
  if (!canAnswerByKeys(qs, answers)) return false;
  Future<bool> press(List<String> keys) async {
    await io.awaitQuiet(pane);
    if (!questionDialogShown(await io.readVisible(pane))) return false;
    await io.sendKeys(pane, keys);
    return true;
  }

  for (final q in qs) {
    final c = _choiceFor(q, answers[q.question])!;
    final other = c.other;
    // Número de la fila de texto libre.
    final free = q.options.length + 1;
    if (q.multiSelect) {
      for (final n in c.picks) {
        if (!await press(['$n'])) return false;
        await Future<void>.delayed(pause);
      }
      if (other == null) {
        if (!await press(['Right'])) return false;
      } else {
        if (!await press(['$free'])) return false;
        await Future<void>.delayed(pause);
        final line = _cursorLine(await io.readVisible(pane));
        final at = int.tryParse(line?.split('.').first ?? '');
        if (at == null || at > free) return false;
        if (at < free) {
          if (!await press([for (var i = at; i < free; i++) 'Down'])) {
            return false;
          }
        }
        final row = RegExp('^$free\\.\\s+\\[.\\]\\s+Type something');
        if (!await _settledCursor(io, pane, row, pause)) return false;
        await io.submitText(pane, other);
        final submit = RegExp(r'^(Submit|Next)\b');
        if (!await _settledCursor(io, pane, submit, pause)) return false;
        await io.sendKeys(pane, ['Enter']);
      }
    } else if (other != null) {
      if (!await press(['$free'])) return false;
      final row = RegExp('^$free\\.\\s+Type something');
      if (!await _settledCursor(io, pane, row, pause)) return false;
      await io.submitText(pane, other);
    } else {
      if (!await press(['${c.picks.single}'])) return false;
    }
    await Future<void>.delayed(pause);
  }
  if (qs.length > 1 || qs.any((q) => q.multiSelect)) {
    final q0 = qs.first;
    // Con una sola pregunta no hay revisión: «Derecha» deja el cursor en
    // «Submit» (2.1.358) y falta el Enter.
    final onSubmit =
        qs.length == 1 && _choiceFor(q0, answers[q0.question])!.other == null;
    return _confirmReview(io, pane, pause, enterOnSubmit: onSubmit);
  }
  return true;
}

/// Sondea la pantalla de revisión y pulsa «Submit answers» si sale. Si el
/// diálogo desaparece, ya se envió. False si se queda en la pregunta.
///
/// Con [enterOnSubmit], si el cursor está en «Submit» pulsa Enter, una vez.
Future<bool> _confirmReview(
  TerminalIo io,
  String pane,
  Duration pause, {
  bool enterOnSubmit = false,
}) async {
  var gone = 0;
  var entered = !enterOnSubmit;
  bool onSubmit(String s) =>
      questionDialogShown(s) && _cursorLine(s)?.trim() == 'Submit';
  for (var i = 0; i < _repaintAttempts * 2; i++) {
    if (i > 0) await Future<void>.delayed(pause);
    var screen = await io.readVisible(pane);
    if (_reviewShown(screen)) {
      await io.awaitQuiet(pane);
      screen = await io.readVisible(pane);
      if (_reviewShown(screen)) {
        await io.sendKeys(pane, ['1']);
        return true;
      }
    }
    if (!entered && onSubmit(screen)) {
      await io.awaitQuiet(pane);
      screen = await io.readVisible(pane);
      if (onSubmit(screen)) {
        entered = true;
        await io.sendKeys(pane, ['Enter']);
        continue;
      }
    }
    // Dos lecturas sin diálogo, para no confundirlo con un repintado.
    gone = questionDialogShown(screen) ? 0 : gone + 1;
    if (gone >= 2) return true;
  }
  return false;
}
