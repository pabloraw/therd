import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/config.dart';
import 'package:therd_daemon/src/doctor.dart';
import 'package:therd_daemon/src/installer.dart';

import 'support.dart';

void main() {
  late Directory tmp;
  late FakeHerdr core;
  late TherdPaths paths;

  setUp(() async {
    tmp = makeTemp('doctor');
    core = FakeHerdr('${tmp.path}/h.sock');
    await core.start();
    paths = TherdPaths(
      home: tmp.path,
      claudeDir: '${tmp.path}/claude',
      configDir: '${tmp.path}/cfg',
      herdrSocket: core.path,
    );
    Directory(paths.claudeDir).createSync();
  });

  tearDown(() async {
    await core.stop();
    tmp.deleteSync(recursive: true);
  });

  Future<Map<String, CheckResult>> doctor() async {
    final results = await runDoctor(
      paths: paths,
      config: TherdConfig(token: 't', hookPort: 0, appPort: 0, lanHosts: []),
      bindOverride: '127.0.0.1',
    );
    return {for (final r in results) r.title: r};
  }

  test('versión, documento y terminales sin sesión registrada', () async {
    core.handlers['server.status'] = (_) => {
      'result': {'version': '0.1.23'},
    };
    core.spaces = [
      {'id': 'sp1', 'name': '', 'tabs': <Object>[]},
    ];
    core.add(terminalJson('t1'));

    final r = await doctor();
    expect(r['Versión de herdr-core']!.detail, '0.1.23');
    expect(r['Documento herdr-app legible']!.detail, '1 spaces');
    expect(
      r['Terminales con Claude Code sin sesión registrada']!.detail,
      startsWith('t1:'),
    );
    expect(r.values.where((c) => c.level == CheckLevel.fail), isEmpty);
  });

  test('documento sin escribir: solo avisa', () async {
    core.handlers['doc.get'] = (_) => {
      'result': {'version': 0, 'value': null},
    };
    final r = await doctor();
    expect(r['Sin documento herdr-app']!.level, CheckLevel.warn);
  });

  test('hooks sin la cabecera X-Hc-Terminal', () async {
    final old = {
      'hooks': {
        'Stop': [
          {
            'hooks': [
              {
                'type': 'http',
                'headers': {managedHeader: '1', 'X-Herdr-Pane': 'x'},
              },
            ],
          },
        ],
      },
    };
    File(paths.settingsFile).writeAsStringSync(jsonEncode(old));
    final r = await doctor();
    expect(
      r['Hooks de therd de una versión anterior']!.detail,
      contains('Stop'),
    );
  });
}
