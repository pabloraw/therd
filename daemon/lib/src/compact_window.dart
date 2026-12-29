import 'dart:convert';
import 'dart:io';

import 'transcript_parser.dart' show contextWindowFor;

/// Dónde compacta Claude Code cuando nadie lo ha fijado («auto»). No lo
/// publica: es una aproximación por lo observado en sesiones reales, que con
/// Opus 5.6 compactan solas entre 200k y 360k tokens.
const _autoWindows = {'claude-opus-5-6': 400000};

/// Mínimo que acepta Claude Code en `autoCompactWindow`.
const _minWindow = 100000;

/// Tokens a los que Claude Code compacta, según `autoCompactWindow` del
/// `settings.json` del usuario. Es sobre lo que se mide el contexto usado: la
/// ventana entera del modelo casi nunca llega a llenarse.
class CompactWindows {
  CompactWindows(this.settingsFile);

  final String settingsFile;

  (DateTime, int)? _stamp;
  Map<String, Object?> _settings = const {};

  /// Ventana para [model] con [tokens] ya usados. Nunca pasa de la del modelo.
  int windowFor(String? model, int tokens) {
    final full = contextWindowFor(model, tokens);
    final id = _canonical(model);
    final compact = _configured(id) ?? _autoWindows[id];
    return compact == null || compact > full ? full : compact;
  }

  /// Lo fijado para el modelo o, si no tiene entrada, lo general. Null si no
  /// hay nada o está en «auto».
  int? _configured(String id) {
    final settings = _read();
    final models = settings['modelSettings'];
    if (models is Map) {
      for (final e in models.entries) {
        final v = e.value;
        if (_canonical('${e.key}') == id &&
            v is Map &&
            v['autoCompactWindow'] != null) {
          return _valid(v['autoCompactWindow']);
        }
      }
    }
    return _valid(settings['autoCompactWindow']);
  }

  static int? _valid(Object? v) =>
      v is num && v >= _minWindow ? v.toInt() : null;

  /// Relee el fichero solo si ha cambiado: `/autocompact` lo escribe en
  /// caliente. Si no se puede leer, se queda con lo último que valía.
  Map<String, Object?> _read() {
    try {
      final file = File(settingsFile);
      final st = file.statSync();
      final stamp = (st.modified, st.size);
      if (stamp != _stamp) {
        final j = jsonDecode(file.readAsStringSync());
        if (j is Map<String, Object?>) _settings = j;
        _stamp = stamp;
      }
    } on FileSystemException {
      // Sin fichero, o a medio sustituir.
    } on FormatException {
      // A medio escribir: se reintenta en la próxima respuesta.
    }
    return _settings;
  }

  /// Nombre del modelo sin proveedor, fecha ni `[1m]`.
  static String _canonical(String? model) {
    final m = (model ?? '').toLowerCase();
    return RegExp(r'claude-[a-z]+(-\d{1,2}(?!\d))*').stringMatch(m) ?? m;
  }
}
