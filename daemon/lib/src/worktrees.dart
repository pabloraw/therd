import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Fallo al crear o quitar un worktree. [dirty]: tiene cambios sin commitear.
class WorktreeException implements Exception {
  WorktreeException(this.message, {this.dirty = false});
  final String message;
  final bool dirty;

  @override
  String toString() => 'WorktreeException: $message';
}

/// El checkout de git en el que está una carpeta.
class WorktreeInfo {
  const WorktreeInfo({
    required this.repoName,
    required this.checkout,
    required this.mainCheckout,
    this.branch,
    this.isLinked = false,
  });

  /// Nombre de la carpeta del checkout principal.
  final String repoName;

  /// Null con HEAD suelto.
  final String? branch;

  /// Raíz de este checkout.
  final String checkout;

  /// Raíz del checkout principal (la misma que [checkout] si no es enlazado).
  final String mainCheckout;

  /// ¿Es un worktree enlazado?
  final bool isLinked;
}

/// Worktrees con git directo: herdr-core no sabe de ellos. Los argumentos van
/// sueltos, nunca por una shell, y nada se fuerza.
class Worktrees {
  Worktrees({Map<String, String>? env}) : _env = env ?? Platform.environment;

  final Map<String, String> _env;

  /// Checkout de [cwd], o null si no está en un repo. No lanza.
  Future<WorktreeInfo?> info(String cwd) async {
    if (cwd.isEmpty) return null;
    try {
      final r = await _git(cwd, [
        'rev-parse',
        '--path-format=absolute',
        '--show-toplevel',
        '--git-dir',
        '--git-common-dir',
      ]);
      if (r.exitCode != 0) return null;
      final lines = const LineSplitter().convert(r.stdout);
      if (lines.length < 3) return null;
      final checkout = lines[0];
      final common = lines[2];
      final linked = lines[1] != common;
      var main = checkout;
      if (linked) {
        main = p.basename(common) == '.git'
            ? p.dirname(common)
            : await _firstWorktree(cwd) ?? checkout;
      }
      final b = await _git(cwd, ['branch', '--show-current']);
      final branch = b.stdout.trim();
      return WorktreeInfo(
        repoName: p.basename(main),
        branch: b.exitCode == 0 && branch.isNotEmpty ? branch : null,
        checkout: checkout,
        mainCheckout: main,
        isLinked: linked,
      );
    } on ProcessException {
      return null;
    } on WorktreeException {
      return null;
    }
  }

  /// Crea un worktree de [branch] para el repo de [cwd] y devuelve su ruta. Si
  /// la rama no existe nace de [base] (por defecto, el HEAD de [cwd]); si
  /// existe y no se pide base, se usa tal cual.
  Future<String> create(String cwd, String branch, {String? base}) async {
    await _checkBranch(cwd, branch);
    if (base != null && base.startsWith('-')) {
      throw WorktreeException('La base «$base» no es válida');
    }
    final repo = await info(cwd);
    if (repo == null) throw WorktreeException('$cwd no es un repo de git');

    final exists =
        (await _git(repo.checkout, [
          'show-ref',
          '--verify',
          '--quiet',
          'refs/heads/$branch',
        ])).exitCode ==
        0;
    if (exists && base != null) {
      throw WorktreeException('La rama «$branch» ya existe');
    }
    final path = p.join(
      _worktreesDir(),
      repo.repoName,
      branch.replaceAll('/', '-'),
    );
    if (FileSystemEntity.typeSync(path) != FileSystemEntityType.notFound) {
      throw WorktreeException('Ya existe $path');
    }

    // Una base remota se trae antes; sin red vale lo que haya en local.
    if (base != null && base.startsWith('origin/')) {
      // Lo que se pasa a `fetch` es un refspec: con `:` escribiría refs
      // locales.
      final name = base.substring('origin/'.length);
      final valid = await _git(repo.checkout, [
        'check-ref-format',
        'refs/heads/$name',
      ]);
      if (valid.exitCode != 0) {
        throw WorktreeException('La base «$base» no es válida');
      }
      try {
        await _git(repo.checkout, [
          'fetch',
          '-q',
          'origin',
          '--',
          name,
        ], timeout: const Duration(seconds: 30));
      } on WorktreeException {
        // Tardó demasiado.
      }
    }
    final r = await _git(repo.checkout, [
      'worktree',
      'add',
      if (!exists) ...['--no-track', '-b', branch],
      '--',
      path,
      if (exists) branch else ?base,
    ], timeout: const Duration(minutes: 2));
    if (r.exitCode != 0) throw WorktreeException(_why(r));

    await _copyIncluded(repo.mainCheckout, path);
    return path;
  }

  /// Lanza si quitar el worktree [checkout] fallaría o perdería algo: cambios,
  /// bloqueo, submódulos, un rebase a medias o commits sin rama. No toca nada,
  /// así que sirve para comprobarlo antes de cerrar sus terminales.
  Future<WorktreeInfo> checkRemovable(String checkout) async {
    final repo = await info(checkout);
    if (repo == null || !repo.isLinked) {
      throw WorktreeException('$checkout no es un worktree enlazado');
    }
    Future<String> out(List<String> args) async {
      final r = await _git(repo.checkout, args);
      if (r.exitCode != 0) throw WorktreeException(_why(r));
      return r.stdout.trim();
    }

    final status = await out([
      'status',
      '--porcelain',
      '--untracked-files=normal',
    ]);
    if (status.isNotEmpty) {
      throw WorktreeException(
        'El worktree tiene cambios sin commitear',
        dirty: true,
      );
    }
    final gitDir = await out([
      'rev-parse',
      '--path-format=absolute',
      '--git-dir',
    ]);
    bool has(String name) =>
        FileSystemEntity.typeSync(p.join(gitDir, name)) !=
        FileSystemEntityType.notFound;
    if (has('locked')) throw WorktreeException('El worktree está bloqueado');
    if (has('rebase-merge') || has('rebase-apply')) {
      throw WorktreeException('El worktree tiene un rebase a medias');
    }
    // Git se niega a quitar uno con submódulos inicializados.
    final staged = await out(['ls-files', '--stage', '-z']);
    final submodules = staged
        .split('\x00')
        .where((l) => l.startsWith('160000 '))
        .map((l) => l.substring(l.indexOf('\t') + 1));
    if (has('modules') ||
        submodules.any(
          (m) =>
              FileSystemEntity.typeSync(p.join(repo.checkout, m, '.git')) !=
              FileSystemEntityType.notFound,
        )) {
      throw WorktreeException('El worktree tiene submódulos');
    }
    if (repo.branch == null) {
      final refs = await out([
        'for-each-ref',
        '--count=1',
        '--contains',
        'HEAD',
        'refs/heads',
        'refs/tags',
        'refs/remotes',
      ]);
      if (refs.isEmpty) {
        throw WorktreeException(
          'El worktree tiene commits que no están en ninguna rama',
        );
      }
    }
    return repo;
  }

  /// Quita el worktree enlazado [checkout]. La rama se queda. Si
  /// [checkRemovable] lanza, no toca nada.
  Future<void> remove(String checkout) async {
    final repo = await checkRemovable(checkout);
    final r = await _git(repo.mainCheckout, [
      'worktree',
      'remove',
      '--',
      repo.checkout,
    ], timeout: const Duration(minutes: 2));
    if (r.exitCode != 0) {
      throw WorktreeException(
        _why(r),
        dirty: r.stderr.contains('modified or untracked'),
      );
    }
  }

  Future<void> _checkBranch(String cwd, String branch) async {
    final invalid = WorktreeException('La rama «$branch» no es válida');
    if (branch.isEmpty || branch.startsWith('-')) throw invalid;
    // `--branch` expande `@{-1}`: tiene que devolver lo mismo que entra.
    final r = await _git(cwd, ['check-ref-format', '--branch', branch]);
    if (r.exitCode != 0 || r.stdout.trim() != branch) throw invalid;
  }

  Future<String?> _firstWorktree(String cwd) async {
    final r = await _git(cwd, ['worktree', 'list', '--porcelain']);
    const prefix = 'worktree ';
    final first = const LineSplitter().convert(r.stdout).firstOrNull;
    return r.exitCode == 0 && first != null && first.startsWith(prefix)
        ? first.substring(prefix.length)
        : null;
  }

  /// El mismo sitio que usa herdr-app: `worktrees.directory` de sus ajustes o,
  /// si no está, `~/.herdr/worktrees`.
  String _worktreesDir() {
    final home = _env['HOME'] ?? '.';
    final appHome =
        _env['HERDR_APP_HOME'] ?? p.join(home, '.config', 'herdr-app');
    Object? dir;
    try {
      final j = jsonDecode(
        File(p.join(appHome, 'settings.json')).readAsStringSync(),
      );
      if (j is Map && j['worktrees'] is Map) {
        dir = (j['worktrees'] as Map)['directory'];
      }
    } on FileSystemException {
      // Sin ajustes de herdr-app.
    } on FormatException {
      // Ajustes ilegibles.
    }
    if (dir is! String || dir.isEmpty) return p.join(home, '.herdr/worktrees');
    return dir.startsWith('~') ? '$home${dir.substring(1)}' : dir;
  }

  /// Copia al worktree nuevo lo que pida `.worktreeinclude`. Solo lo ignorado
  /// por git: lo versionado ya viene en el checkout.
  Future<void> _copyIncluded(String main, String path) async {
    final List<String> patterns;
    try {
      patterns = await File(p.join(main, '.worktreeinclude')).readAsLines();
    } on FileSystemException {
      return;
    }
    for (final pattern in patterns) {
      final t = pattern.trim();
      if (t.isEmpty || t.startsWith('#')) continue;
      final r = await _git(main, [
        'ls-files',
        '-z',
        '--others',
        '--ignored',
        '--exclude-standard',
        '--',
        t,
      ]);
      if (r.exitCode != 0) continue;
      for (final file in r.stdout.split('\x00')) {
        if (file.isEmpty) continue;
        try {
          final to = p.join(path, file);
          await Directory(p.dirname(to)).create(recursive: true);
          await File(p.join(main, file)).copy(to);
        } on FileSystemException {
          // Lo que no se pueda copiar no impide usar el worktree.
        }
      }
    }
  }

  static String _why(({int exitCode, String stdout, String stderr}) r) {
    final lines = const LineSplitter().convert(r.stderr.trim());
    return lines.lastOrNull ?? 'git terminó con código ${r.exitCode}';
  }

  Future<({int exitCode, String stdout, String stderr})> _git(
    String dir,
    List<String> args, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final Process process;
    try {
      process = await Process.start(
        'git',
        ['-C', dir, ...args],
        environment: {..._env, 'LC_ALL': 'C', 'GIT_TERMINAL_PROMPT': '0'},
        includeParentEnvironment: false,
      );
    } on ProcessException catch (e) {
      throw WorktreeException('No se pudo ejecutar git: ${e.message}');
    }
    process.stdin.close().ignore();
    final stdout = process.stdout.transform(utf8.decoder).join();
    final stderr = process.stderr.transform(utf8.decoder).join();
    var expired = false;
    final timer = Timer(timeout, () {
      expired = true;
      process.kill();
    });
    final code = await process.exitCode;
    timer.cancel();
    if (expired) throw WorktreeException('git no respondió a tiempo');
    return (exitCode: code, stdout: await stdout, stderr: await stderr);
  }
}
