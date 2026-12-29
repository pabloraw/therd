import 'dart:convert';
import 'dart:io';

import 'claude_sessions.dart';
import 'config.dart';
import 'herdr_client.dart';
import 'installer.dart';
import 'notifier.dart';

enum CheckLevel { ok, warn, fail }

class CheckResult {
  const CheckResult(this.level, this.title, [this.detail = '']);
  final CheckLevel level;
  final String title;
  final String detail;
}

Future<bool> _portFree(String host, int port) async {
  try {
    final s = await ServerSocket.bind(host, port);
    await s.close();
    return true;
  } catch (_) {
    return false;
  }
}

/// herdr-core: responde, su versión, el documento de herdr-app y las terminales
/// con Claude Code de las que no se sabe la sesión. Solo lee.
Future<List<CheckResult>> _checkCore(TherdPaths paths) async {
  final herdr = HerdrClient(
    paths.herdrSocket,
    sessions: ClaudeSessions(paths.sessionsDir),
  );
  final List<HerdrAgent> agents;
  try {
    agents = await herdr.agentList();
  } on HerdrException catch (e) {
    return [CheckResult(CheckLevel.fail, 'herdr-core no responde', e.message)];
  }
  final claude = agents.where((a) => a.isClaude).length;
  final out = [
    CheckResult(
      CheckLevel.ok,
      'herdr-core responde a terminal.list',
      '$claude sesiones de Claude Code, ${agents.length} terminales en total',
    ),
  ];

  try {
    final status = await herdr.call('server.status');
    out.add(
      CheckResult(
        CheckLevel.ok,
        'Versión de herdr-core',
        '${status['version'] ?? 'desconocida'}',
      ),
    );
  } on HerdrException catch (e) {
    out.add(CheckResult(CheckLevel.warn, 'Versión de herdr-core', e.message));
  }

  // De este documento salen los spaces y las tabs de la lista.
  const noNames = 'La lista de la app saldrá sin nombres de space ni de tab.';
  try {
    final doc = await herdr.call('doc.get', {'name': 'herdr-app'});
    final value = doc['value'];
    final spaces = value is Map ? value['spaces'] : null;
    out.add(
      spaces is List
          ? CheckResult(
              CheckLevel.ok,
              'Documento herdr-app legible',
              '${spaces.length} spaces',
            )
          : CheckResult(
              CheckLevel.warn,
              value == null
                  ? 'Sin documento herdr-app'
                  : 'Documento herdr-app con un formato desconocido',
              value == null ? '¿Se ha abierto herdr-app? $noNames' : noNames,
            ),
    );
  } on HerdrException catch (e) {
    out.add(
      CheckResult(
        CheckLevel.warn,
        'No se pudo leer el documento herdr-app',
        '${e.message}. $noNames',
      ),
    );
  }

  final unknown = [
    for (final a in agents)
      if (a.agent == 'claude' && !a.isClaude) a.paneId,
  ];
  if (unknown.isNotEmpty) {
    out.add(
      CheckResult(
        CheckLevel.warn,
        'Terminales con Claude Code sin sesión registrada',
        '${unknown.join(', ')}: sin entrada en ${paths.sessionsDir}. therd no '
            'sabe qué sesión corre en ellas; reábrela en cada una con '
            'claude --resume.',
      ),
    );
  }
  return out;
}

/// Eventos con hooks de therd que no mandan la terminal en `X-Hc-Terminal`
/// (instalados por una versión anterior).
List<String> _staleHookEvents(Map<String, dynamic> settings) {
  final hooks = settings['hooks'];
  if (hooks is! Map) return const [];
  bool stale(Object? h) {
    final headers = h is Map ? h['headers'] : null;
    return headers is Map &&
        headers.containsKey(managedHeader) &&
        !headers.containsKey('X-Hc-Terminal');
  }

  return [
    for (final MapEntry(:key, :value) in hooks.entries)
      if (value is List &&
          value.any((g) {
            final inner = g is Map ? g['hooks'] : null;
            return inner is List && inner.any(stale);
          }))
        '$key',
  ];
}

/// Diagnóstico de la instalación. No modifica nada.
Future<List<CheckResult>> runDoctor({
  required TherdPaths paths,
  required TherdConfig config,
  String? bindOverride,
}) async {
  final out = <CheckResult>[];

  // Config
  out.add(
    File(paths.configFile).existsSync()
        ? CheckResult(CheckLevel.ok, 'Configuración', paths.configFile)
        : CheckResult(
            CheckLevel.warn,
            'Sin configuración todavía',
            'Se creará con token aleatorio en ${paths.configFile} al ejecutar '
                'therd install o therd serve.',
          ),
  );

  if (!Platform.isWindows && File(paths.configFile).existsSync()) {
    try {
      final mode = File(paths.configFile).statSync().mode & 0x1ff;
      if (mode != 0x180) {
        out.add(
          CheckResult(
            CheckLevel.warn,
            'Permisos de la configuración',
            'config.json tiene modo ${mode.toRadixString(8)} y guarda el token; '
                'debería ser 600 (chmod 600 ${paths.configFile}).',
          ),
        );
      }
    } catch (_) {}
  }

  // herdr-core
  if (!File(paths.herdrSocket).existsSync()) {
    out.add(
      CheckResult(
        CheckLevel.fail,
        'Socket de herdr-core no encontrado',
        '${paths.herdrSocket} (¿herdr-core está en marcha? Compruébalo con '
            'hc server status, o indica el socket con --herdr-socket o '
            'HC_SOCKET)',
      ),
    );
  } else {
    out.addAll(await _checkCore(paths));
  }

  // Notificaciones ntfy
  final ntfy = config.ntfy;
  if (ntfy == null) {
    out.add(
      const CheckResult(
        CheckLevel.ok,
        'Notificaciones push desactivadas',
        'Añade "ntfy" (url, topic y token opcional) al config.json para activarlas.',
      ),
    );
  } else {
    final problem = await NtfyClient(ntfy).health();
    out.add(
      problem == null
          ? CheckResult(
              CheckLevel.ok,
              'ntfy responde',
              '${ntfy.url}, tema ${ntfy.topic}',
            )
          : CheckResult(
              CheckLevel.warn,
              'ntfy no responde',
              '${ntfy.url} ($problem)',
            ),
    );
  }

  // Tailscale
  final ts = await detectTailscaleIp();
  final host = bindOverride ?? config.bindHost ?? ts;
  if (ts != null) {
    out.add(CheckResult(CheckLevel.ok, 'IP de Tailscale', ts));
  } else {
    out.add(
      CheckResult(
        CheckLevel.warn,
        'No se detectó IP de Tailscale',
        'Sin ella el WebSocket solo escucharía en 127.0.0.1. '
            'Usa --bind o bindHost en la configuración.',
      ),
    );
  }

  // Red local (la app la prueba antes que Tailscale)
  final lan = config.lanHosts ?? await detectLanIps();
  out.add(
    lan.isNotEmpty
        ? CheckResult(CheckLevel.ok, 'Red local', lan.join(', '))
        : CheckResult(
            CheckLevel.warn,
            'Sin red local',
            config.lanHosts == null
                ? 'No se detectó IP privada: la app solo podrá entrar por Tailscale.'
                : 'lanHosts está vacío en la configuración: solo Tailscale.',
          ),
  );

  // Puertos
  for (final (label, h, port) in [
    ('Puerto de hooks', '127.0.0.1', config.hookPort),
    ('Puerto de la app', host ?? '127.0.0.1', config.appPort),
  ]) {
    out.add(
      await _portFree(h, port)
          ? CheckResult(CheckLevel.ok, '$label libre', '$h:$port')
          : CheckResult(
              CheckLevel.warn,
              '$label ocupado',
              '$h:$port (¿therd ya está en marcha?)',
            ),
    );
  }

  // Hooks instalados
  final inst = Installer(
    settingsFile: paths.settingsFile,
    port: config.hookPort,
  );
  try {
    final found = inst.installedEvents();
    if (found.length == hookEvents.length) {
      out.add(
        CheckResult(
          CheckLevel.ok,
          'Hooks de therd instalados',
          '${found.length} eventos en ${paths.settingsFile}',
        ),
      );
    } else if (found.isEmpty) {
      out.add(
        CheckResult(
          CheckLevel.warn,
          'Hooks de therd sin instalar',
          'Ejecuta therd install (o instala el plugin de plugin/).',
        ),
      );
    } else {
      final missing = hookEvents.where((e) => !found.contains(e)).join(', ');
      out.add(
        CheckResult(
          CheckLevel.warn,
          'Hooks de therd incompletos',
          'Faltan: $missing. Ejecuta therd install.',
        ),
      );
    }
    final settings = File(paths.settingsFile).existsSync()
        ? File(paths.settingsFile).readAsStringSync()
        : '';
    if (settings.contains(r'$THERD_TOKEN') &&
        (Platform.environment['THERD_TOKEN'] ?? '').isEmpty) {
      out.add(
        const CheckResult(
          CheckLevel.warn,
          'THERD_TOKEN no está definida en este entorno',
          'Los hooks usan la variable THERD_TOKEN. Sin ella siguen '
              'funcionando (el daemon acepta hooks sin token en 127.0.0.1), '
              'pero con ella se rechazan los de un token ajeno.',
        ),
      );
    }
    if (File(paths.settingsFile).existsSync() && settings.trim().isNotEmpty) {
      final json = Map<String, dynamic>.from(jsonDecode(settings) as Map);
      final stale = _staleHookEvents(json);
      if (stale.isNotEmpty) {
        out.add(
          CheckResult(
            CheckLevel.warn,
            'Hooks de therd de una versión anterior',
            'No mandan la cabecera X-Hc-Terminal en: ${stale.join(', ')}. '
                'Ejecuta therd install y reabre las sesiones de Claude Code.',
          ),
        );
      }
      // Moshi
      final w = moshiWarnings(json);
      out.add(
        w.isEmpty
            ? const CheckResult(CheckLevel.ok, 'Sin hooks de Moshi')
            : CheckResult(CheckLevel.warn, 'Convivencia con Moshi', w.first),
      );
    }
  } on FormatException catch (e) {
    out.add(
      CheckResult(
        CheckLevel.fail,
        'No se pudo leer ${paths.settingsFile}',
        e.message,
      ),
    );
  }
  return out;
}
