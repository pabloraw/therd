import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:therd_daemon/src/worktrees.dart';

import 'support.dart';

void git(String dir, List<String> args) {
  final r = Process.runSync('git', ['-C', dir, ...args]);
  if (r.exitCode != 0) throw StateError('git $args: ${r.stderr}');
}

/// Repo nuevo con un commit en `main`, un `.env` ignorado y su
/// `.worktreeinclude`.
String makeRepo(String root) {
  final repo = '$root/repo';
  Directory(repo).createSync();
  git(repo, ['init', '-q', '-b', 'main']);
  git(repo, ['config', 'user.email', 't@example.com']);
  git(repo, ['config', 'user.name', 't']);
  git(repo, ['config', 'commit.gpgsign', 'false']);
  File('$repo/.gitignore').writeAsStringSync('.env\nconf/\n');
  File(
    '$repo/.worktreeinclude',
  ).writeAsStringSync('# secretos\n.env\nconf/local.json\n');
  File('$repo/a.txt').writeAsStringSync('a\n');
  git(repo, ['add', '.']);
  git(repo, ['commit', '-qm', 'inicio']);
  File('$repo/.env').writeAsStringSync('X=1\n');
  Directory('$repo/conf').createSync();
  File('$repo/conf/local.json').writeAsStringSync('{}');
  return repo;
}

void main() {
  late Directory tmp;
  late String root;
  late String repo;
  late Worktrees worktrees;

  setUp(() {
    tmp = makeTemp('wt');
    root = tmp.resolveSymbolicLinksSync();
    repo = makeRepo(root);
    worktrees = Worktrees(
      env: {
        ...Platform.environment,
        'HOME': root,
        'HERDR_APP_HOME': '$root/app',
      },
    );
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('info del principal, de una subcarpeta y fuera de un repo', () async {
    Directory('$repo/sub').createSync();
    final i = (await worktrees.info('$repo/sub'))!;
    expect(
      (i.repoName, i.branch, i.checkout, i.mainCheckout, i.isLinked),
      ('repo', 'main', repo, repo, false),
    );
    expect(await worktrees.info(root), isNull);
    expect(await worktrees.info('$root/no-existe'), isNull);
    expect(await worktrees.info(''), isNull);
  });

  test('crear en ~/.herdr/worktrees con lo de .worktreeinclude', () async {
    final path = await worktrees.create(repo, 'feat/uno');
    expect(path, '$root/.herdr/worktrees/repo/feat-uno');
    expect(File('$path/.env').readAsStringSync(), 'X=1\n');
    expect(File('$path/conf/local.json').existsSync(), isTrue);

    final i = (await worktrees.info(path))!;
    expect(
      (i.repoName, i.branch, i.checkout, i.mainCheckout, i.isLinked),
      ('repo', 'feat/uno', path, repo, true),
    );
  });

  test('el directorio de los ajustes de herdr-app, con ~', () async {
    Directory('$root/app').createSync();
    File('$root/app/settings.json').writeAsStringSync(
      jsonEncode({
        'worktrees': {'directory': '~/wts'},
      }),
    );
    expect(await worktrees.create(repo, 'dos'), '$root/wts/repo/dos');
  });

  test('con base, con rama existente y repetido', () async {
    git(repo, ['branch', 'vieja']);
    File('$repo/b.txt').writeAsStringSync('b\n');
    git(repo, ['add', 'b.txt']);
    git(repo, ['commit', '-qm', 'b']);

    final nueva = await worktrees.create(repo, 'nueva', base: 'vieja');
    expect(File('$nueva/b.txt').existsSync(), isFalse);
    final vieja = await worktrees.create(repo, 'vieja');
    expect((await worktrees.info(vieja))!.branch, 'vieja');

    await expectLater(
      worktrees.create(repo, 'nueva'),
      throwsA(isA<WorktreeException>()),
    );
    await expectLater(
      worktrees.create(repo, 'main', base: 'vieja'),
      throwsA(isA<WorktreeException>()),
    );
  });

  test('ramas y bases que parecen opciones o no valen', () async {
    for (final bad in ['-f', '--force', '', 'a..b', 'con espacio', '@{-1}']) {
      await expectLater(
        worktrees.create(repo, bad),
        throwsA(isA<WorktreeException>()),
        reason: bad,
      );
    }
    await expectLater(
      worktrees.create(repo, 'ok', base: '--detach'),
      throwsA(isA<WorktreeException>()),
    );
    expect(Directory('$root/.herdr').existsSync(), isFalse);
  });

  test('quitar: limpio sí, con cambios o sin seguimiento no', () async {
    final path = await worktrees.create(repo, 'feat/uno');
    final dirty = throwsA(
      isA<WorktreeException>().having((e) => e.dirty, 'dirty', isTrue),
    );

    File(p.join(path, 'nuevo.txt')).writeAsStringSync('x');
    await expectLater(worktrees.remove(path), dirty);
    File(p.join(path, 'nuevo.txt')).deleteSync();
    File(p.join(path, 'a.txt')).writeAsStringSync('cambiado\n');
    await expectLater(worktrees.remove(path), dirty);
    expect(Directory(path).existsSync(), isTrue);

    git(path, ['checkout', '-q', '--', 'a.txt']);
    await worktrees.remove(path);
    expect(Directory(path).existsSync(), isFalse);
    // La rama se queda.
    git(repo, ['show-ref', '--verify', '--quiet', 'refs/heads/feat/uno']);
  });

  test('el checkout principal no se quita', () async {
    await expectLater(
      worktrees.remove(repo),
      throwsA(isA<WorktreeException>()),
    );
    expect(File('$repo/a.txt').existsSync(), isTrue);
  });

  Matcher refused(String why) => throwsA(
    isA<WorktreeException>().having((e) => e.message, 'message', contains(why)),
  );

  test('bloqueado: se dice antes de intentarlo', () async {
    final path = await worktrees.create(repo, 'feat/uno');
    git(repo, ['worktree', 'lock', path]);
    await expectLater(worktrees.checkRemovable(path), refused('bloqueado'));
    expect(Directory(path).existsSync(), isTrue);
  });

  test('con submódulos inicializados', () async {
    final sub = '$root/sub';
    Directory(sub).createSync();
    git(sub, ['init', '-q']);
    git(sub, [
      '-c',
      'user.name=t',
      '-c',
      'user.email=t@t',
      '-c',
      'commit.gpgsign=false',
      'commit',
      '-q',
      '--allow-empty',
      '-m',
      's',
    ]);
    git(repo, [
      '-c',
      'protocol.file.allow=always',
      'submodule',
      'add',
      '-q',
      sub,
      'mod',
    ]);
    git(repo, ['commit', '-qm', 'sub']);
    final path = await worktrees.create(repo, 'feat/uno');
    // Sin inicializar, git sí lo quita.
    await worktrees.checkRemovable(path);
    git(path, [
      '-c',
      'protocol.file.allow=always',
      'submodule',
      'update',
      '-q',
      '--init',
    ]);
    await expectLater(worktrees.checkRemovable(path), refused('submódulos'));
  });

  test('HEAD suelto con commits que ninguna rama guarda', () async {
    final path = await worktrees.create(repo, 'feat/uno');
    git(path, ['checkout', '-q', '--detach']);
    // Suelto pero en una rama: no se pierde nada.
    await worktrees.checkRemovable(path);
    git(path, ['commit', '-q', '--allow-empty', '-m', 'suelto']);
    await expectLater(worktrees.remove(path), refused('ninguna rama'));
    expect(Directory(path).existsSync(), isTrue);
  });

  test('una base con refspec no escribe refs locales', () async {
    git(repo, ['branch', 'vieja']);
    git(repo, ['commit', '-q', '--allow-empty', '-m', 'dos']);
    git(repo, ['remote', 'add', 'origin', repo]);
    await expectLater(
      worktrees.create(repo, 'nueva', base: 'origin/main:copia'),
      refused('no es válida'),
    );
    final r = Process.runSync('git', [
      '-C',
      repo,
      'show-ref',
      '--verify',
      'refs/heads/copia',
    ]);
    expect(r.exitCode, isNot(0));
  });
}
