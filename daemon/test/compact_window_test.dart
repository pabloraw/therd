import 'dart:io';

import 'package:test/test.dart';
import 'package:therd_daemon/src/compact_window.dart';

void main() {
  late Directory dir;
  late File file;
  late CompactWindows windows;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('compact');
    file = File('${dir.path}/settings.json');
    windows = CompactWindows(file.path);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('sin ajustes: 400k en Opus 5.6 y la del modelo en el resto', () {
    expect(windows.windowFor('claude-opus-5-6', 10), 400000);
    expect(windows.windowFor('claude-opus-5-5', 10), 1000000);
    expect(windows.windowFor('claude-haiku-5-5', 10), 200000);
    expect(windows.windowFor(null, 10), 1000000);
  });

  test('manda lo fijado para el modelo, sin pasar de su ventana', () {
    file.writeAsStringSync(
      '{"autoCompactWindow":600000,"modelSettings":{'
      '"claude-opus-5-6":{"autoCompactWindow":300000},'
      '"claude-opus-5-5":{"autoCompactWindow":"auto"},'
      '"claude-haiku-5-5":{"autoCompactWindow":1000000}}}',
    );
    expect(windows.windowFor('claude-opus-5-6', 10), 300000);
    expect(windows.windowFor('claude-opus-5-6[1m]', 10), 300000);
    expect(
      windows.windowFor('us.anthropic.claude-opus-5-6-20261201-v1:0', 10),
      300000,
    );
    // «auto» en el modelo pisa lo general.
    expect(windows.windowFor('claude-opus-5-5', 10), 1000000);
    expect(windows.windowFor('claude-haiku-5-5', 10), 200000);
    // Sin entrada propia vale lo general.
    expect(windows.windowFor('claude-sonnet-5', 10), 600000);
  });

  test('un modelo no hereda la entrada de otro de nombre parecido', () {
    file.writeAsStringSync(
      '{"modelSettings":{"claude-opus-5":{"autoCompactWindow":700000}}}',
    );
    expect(windows.windowFor('claude-opus-5', 10), 700000);
    expect(windows.windowFor('claude-opus-5-20260101', 10), 700000);
    expect(windows.windowFor('claude-opus-5-6', 10), 400000);
  });

  test('relee al cambiar y aguanta un fichero a medias', () {
    file.writeAsStringSync('{"autoCompactWindow":500000}');
    expect(windows.windowFor('claude-opus-5-6', 10), 500000);
    file.writeAsStringSync('{"autoCompact');
    expect(windows.windowFor('claude-opus-5-6', 10), 500000);
    file.writeAsStringSync('{ "autoCompactWindow": 250000 }');
    expect(windows.windowFor('claude-opus-5-6', 10), 250000);
  });
}
