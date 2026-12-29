import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/claude_sessions.dart';

import 'support.dart';

void main() {
  late Directory tmp;
  late FakeClaude claude;

  setUp(() {
    tmp = makeTemp('sess');
    claude = FakeClaude(tmp.path);
  });

  tearDown(() => tmp.deleteSync(recursive: true));

  test('lee pid, sesión, cwd y solo HC_TERMINAL_ID del entorno', () async {
    claude.add(10, 'sess-a', cwd: '/repo', terminal: 't7');
    claude.add(11, 'sess-b');
    final all = await claude.sessions.read();
    expect(all.keys, unorderedEquals([10, 11]));
    expect(all[10]!.sessionId, 'sess-a');
    expect(all[10]!.cwd, '/repo');
    expect(all[10]!.terminalId, 't7');
    expect(all[11]!.terminalId, isNull);
  });

  test('descarta muertos, pids reutilizados y no interactivos', () async {
    claude.add(10, 'viva');
    claude.add(11, 'reutilizado', runningStart: '999');
    claude.add(12, 'sdk', kind: 'sdk');
    claude.add(13, 'muerta');
    Directory('${claude.procDir}/13').deleteSync(recursive: true);
    expect((await claude.sessions.read()).keys, [10]);
  });

  test('tolera basura y no lee lo que no es .json', () async {
    claude.add(10, 'viva');
    File('${claude.sessionsDir}/roto.json').writeAsStringSync('{roto');
    File('${claude.sessionsDir}/lista.json').writeAsStringSync('[1]');
    File('${claude.sessionsDir}/vacio.json').writeAsStringSync('{}');
    File('${claude.sessionsDir}/10.key').writeAsStringSync('secreto');
    Directory('${claude.sessionsDir}/dir.json').createSync();
    expect((await claude.sessions.read()).keys, [10]);
  });

  test('/clear cambia la sesión en el mismo archivo', () async {
    claude.add(10, 'antes', terminal: 't1');
    final sessions = claude.sessions;
    expect((await sessions.read())[10]!.sessionId, 'antes');
    claude.add(10, 'despues', terminal: 't1');
    expect((await sessions.read())[10]!.sessionId, 'despues');
  });

  test('sin carpeta de sesiones no hay ninguna', () async {
    expect(await ClaudeSessions('${tmp.path}/no').read(), isEmpty);
  });

  test('sin /proc no comprueba si vive ni lee el entorno', () async {
    claude.add(10, 'viva', terminal: 't1', runningStart: '999');
    final all = await ClaudeSessions(
      claude.sessionsDir,
      procDir: '${tmp.path}/sin-proc',
    ).read();
    expect(all[10]!.terminalId, isNull);
  });

  test('con el /proc real reconoce el proceso del propio test', () async {
    final stat = File('/proc/$pid/stat').readAsStringSync();
    final start = stat.substring(stat.lastIndexOf(')') + 2).split(' ')[19];
    claude.add(pid, 'yo', procStart: start);
    final all = await ClaudeSessions(claude.sessionsDir).read();
    expect(all[pid]!.sessionId, 'yo');
    expect(all[pid]!.terminalId, Platform.environment['HC_TERMINAL_ID']);
  }, testOn: 'linux');

  test('claude -p dice «interactive», pero no es una sesión', () async {
    claude
      ..add(10, 'tui')
      ..add(11, 'headless', entrypoint: 'sdk-cli');
    expect((await claude.sessions.read()).keys, [10]);
    expect(await claude.sessions.isHeadless(11), isTrue);
    expect(await claude.sessions.isHeadless(10), isFalse);
  });
}
