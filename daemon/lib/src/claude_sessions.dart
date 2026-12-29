import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Sesión interactiva de Claude Code según `~/.claude/sessions/<pid>.json`.
class ClaudeSession {
  const ClaudeSession({
    required this.pid,
    required this.sessionId,
    required this.cwd,
    this.terminalId,
  });

  final int pid;
  final String sessionId;
  final String cwd;

  /// `HC_TERMINAL_ID` del proceso (null sin /proc o fuera de herdr-core).
  final String? terminalId;
}

/// Registro de sesiones vivas de Claude Code: de ahí sale qué sesión corre en
/// cada terminal. Es un formato interno de Claude Code, así que se lee con
/// tolerancia: lo que no se entienda se ignora.
class ClaudeSessions {
  ClaudeSessions(this.sessionsDir, {this.procDir = '/proc'});

  final String sessionsDir;
  final String procDir;

  /// Sesiones vivas por pid. Solo lee `*.json`: en la misma carpeta hay
  /// archivos `.key` con secretos.
  Future<Map<int, ClaudeSession>> read() async {
    final out = <int, ClaudeSession>{};
    final List<FileSystemEntity> files;
    try {
      files = await Directory(sessionsDir).list().toList();
    } on FileSystemException {
      return out;
    }
    final hasProc = await Directory(procDir).exists();
    for (final f in files) {
      if (f is! File || !f.path.endsWith('.json')) continue;
      try {
        final j = jsonDecode(await f.readAsString());
        if (j is! Map) continue;
        final pid = j['pid'];
        final sessionId = j['sessionId'];
        if (pid is! int || sessionId is! String || sessionId.isEmpty) continue;
        // `claude -p` también dice `interactive`: lo delata su entrypoint
        // (`sdk-cli`), y ese no atiende el terminal.
        if (j['kind'] != 'interactive' || j['entrypoint'] != 'cli') continue;
        if (hasProc && !await _alive(pid, j['procStart'])) continue;
        final cwd = j['cwd'];
        out[pid] = ClaudeSession(
          pid: pid,
          sessionId: sessionId,
          cwd: cwd is String ? cwd : '',
          terminalId: hasProc ? await _terminalId(pid) : null,
        );
      } on FileSystemException {
        // Desapareció mientras se leía.
      } on FormatException {
        // A medio escribir o basura.
      }
    }
    return out;
  }

  /// ¿Es [pid] una ejecución sin terminal (`claude -p` o el SDK)?
  Future<bool> isHeadless(int pid) async {
    try {
      final j = jsonDecode(
        await File(p.join(sessionsDir, '$pid.json')).readAsString(),
      );
      final entrypoint = j is Map ? j['entrypoint'] : null;
      return entrypoint is String && entrypoint.startsWith('sdk');
    } on FileSystemException {
      return false;
    } on FormatException {
      return false;
    }
  }

  /// ¿Sigue vivo [pid] y es el mismo proceso (no un pid reutilizado)?
  /// [procStart] se compara con el campo 22 de `/proc/<pid>/stat`.
  Future<bool> _alive(int pid, Object? procStart) async {
    try {
      final stat = await File(p.join(procDir, '$pid', 'stat')).readAsBytes();
      if (procStart == null) return true;
      final text = latin1.decode(stat);
      // El nombre (campo 2) va entre paréntesis y puede llevar espacios: se
      // cuenta desde el último ')', que deja el campo 3 el primero.
      final rest = text
          .substring(text.lastIndexOf(')') + 1)
          .trim()
          .split(RegExp(r'\s+'));
      return rest.length > 19 && rest[19] == '$procStart';
    } on FileSystemException {
      return false;
    }
  }

  /// Del entorno del proceso solo se extrae `HC_TERMINAL_ID`: el resto puede
  /// llevar secretos y no se guarda ni se registra.
  Future<String?> _terminalId(int pid) async {
    const prefix = 'HC_TERMINAL_ID=';
    try {
      final env = await File(p.join(procDir, '$pid', 'environ')).readAsBytes();
      var start = 0;
      for (var i = 0; i <= env.length; i++) {
        if (i < env.length && env[i] != 0) continue;
        if (i - start > prefix.length &&
            String.fromCharCodes(env, start, start + prefix.length) == prefix) {
          return utf8.decode(
            env.sublist(start + prefix.length, i),
            allowMalformed: true,
          );
        }
        start = i + 1;
      }
    } on FileSystemException {
      // Proceso de otro usuario o recién terminado.
    }
    return null;
  }
}
