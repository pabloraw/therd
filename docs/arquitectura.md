# Arquitectura

Cómo funciona therd por dentro. Para instalarlo y usarlo, ver el [README](../README.md). La
especificación original está en [INVESTIGACION.md](../INVESTIGACION.md).

## Piezas

```
Claude Code ──hooks HTTP──▶ therd serve ◀──JSON-RPC por socket── herdr-core ◀── herdr-app
     │                       │    ▲
     └── transcript JSONL ───┘    │ WebSocket (Tailscale, token)
                                  ▼
                              app Android ◀── UnifiedPush (ntfy) ── avisos
```

- **Hooks** (`daemon/lib/src/hook_server.dart`, `hook_router.dart`): Claude Code los manda a
  `127.0.0.1:24600`. Los de permisos, preguntas y planes se retienen mientras hay una app
  conectada, para contestarlos desde el móvil.
- **Transcript** (`transcript_tailer.dart`, `transcript_parser.dart`): el daemon sigue el JSONL
  de cada sesión en `~/.claude/projects` y lo convierte en items de chat.
- **herdr-core** (`herdr_client.dart`): el proceso que mantiene las terminales (`hc`). Da el
  estado de cada una y permite escribirle (`terminal.send`), leer su pantalla (`terminal.read`),
  pulsar teclas (`terminal.keys`), abrirla y cerrarla (`terminal.run`, `terminal.kill`).
  herdr-app es la ventana que las ordena en spaces y tabs.
- **App** (`app_server.dart`): WebSocket en la IP de Tailscale con el token de emparejado. El
  protocolo está en `packages/protocol/`.

## herdr-core y herdr-app

**Terminales.** Cada sesión vive en una terminal de herdr-core, con una dirección como `t7` (en
el protocolo con la app sigue llamándose `paneId`). El daemon se suscribe a `events.subscribe`,
que manda un snapshot, los cambios y un latido cada 15 s, y además refresca la lista cada cierto
tiempo, porque no hay un evento fiable del cambio de programa en primer plano. Las terminales de
otras máquinas (`maquina/t7`) se descartan.

**Qué sesión corre en cada terminal.** herdr-core no lo sabe. Sale del registro de Claude Code,
`~/.claude/sessions/<pid>.json` (`claude_sessions.dart`): se cruza su pid con el del programa en
primer plano de la terminal y, si no coincide, con la variable `HC_TERMINAL_ID` del proceso. Los
hooks la mandan además en la cabecera `X-Hc-Terminal`.

**Spaces y tabs.** Salen del documento `herdr-app` que guarda herdr-core (`doc.get`) y de las
etiquetas `herdr.space` y `herdr.tab` de cada terminal. El documento no tiene esquema publicado:
lo que no se entiende se omite.

**Sin space y fuera de herdr-core.** Son dos casos distintos, y la app los separa con `paneId`:
- Con `paneId` y `workspaceId` vacío, la sesión tiene terminal pero no la etiqueta `herdr.space`
  (p. ej. si se abrió con `hc run`). Sale en «Sin espacio» y se le escribe y se le contestan
  diálogos como a las demás, porque todo va por la terminal.
- Sin `paneId` no hay terminal en la que escribir: sale en «Fuera de herdr». Si un hook manda una
  terminal que herdr-core no tiene (un programa que sobrevive a la suya hereda
  `HC_TERMINAL_ID`), el refresco la descarta.

**Abrir desde el móvil.** Una sesión nueva es `terminal.run` de `claude` en una tab nueva del
space, sin robar el foco en el PC; al salir Claude queda la shell. Los worktrees se crean y se
quitan con git (`worktrees.dart`), en la carpeta de worktrees de herdr-app (por defecto
`~/.herdr/worktrees`), nunca con `--force`.

**Escribir.** Antes de cada envío de texto o teclas se comprueba que Claude Code sigue en primer
plano en esa terminal. Si no, no se escribe nada: en una shell, el texto se ejecutaría como una
orden.

## Imágenes

Cada imagen que manda la app viaja en base64 dentro del mensaje `prompt` (hasta 4 por mensaje).
El daemon la guarda en `~/.cache/therd/uploads` (`THERD_UPLOADS_DIR` para cambiarlo) y pone su
ruta al final del prompt. Claude Code reconoce la ruta y la adjunta como imagen (`[Image #N]`).

**En el chat.** El daemon guarda en `~/.cache/therd/images` (`THERD_IMAGES_DIR` para cambiarlo)
cada imagen que aparece en los transcripts, por su hash: adjuntos del usuario, capturas de
pantalla y Read de imágenes. Los items solo llevan el id (`images` en `user_prompt` y
`tool_call`). La app las pide por HTTP al mismo puerto del WebSocket, con el token en
`Authorization: Bearer`:

- `GET /images/<id>` da una miniatura JPEG de 1024 px como mucho. Se calcula una vez, fuera del
  isolate principal, y se guarda junto al original. Una captura PNG de 500 KB queda en unos 55 KB.
- `GET /images/<id>?full=1` da el original, que solo se pide al abrir la imagen a pantalla completa.

Al arrancar, el daemon borra las subidas de más de 7 días y las imágenes de más de 30 (solo los
archivos con nombres que genera él). Estas últimas se regeneran al releer el transcript.

## Subagentes

Una llamada a `Task` (o `Agent`, en Claude Code reciente) sale como tarjeta propia: icono de
subagente, su `subagent_type` («Subagente» si no viene), la descripción, el estado (Trabajando,
Hecho o Error) y la duración. Sin desplegar enseña la última herramienta que ejecuta o «N
herramientas». Desplegada trae el prompt (recortado), las herramientas que usa en filas compactas
y su respuesta en Markdown.

- **De dónde sale.** Claude Code escribe cada subagente aparte, en
  `<sessionId>/subagents/agent-<agentId>.jsonl`, con un `agent-<agentId>.meta.json` al lado que
  trae el `toolUseId` de la llamada que lo lanzó y `finished` al terminar. El transcript principal
  no lleva sus líneas (siguen descartándose las `isSidechain`). Los subagentes de workflows
  (`subagents/workflows/...`) no traen `toolUseId` y no se enlazan.
- **Quién lo lee.** `SubagentWatcher` (`daemon/lib/src/subagent.dart`) cuelga del `TranscriptHub`.
  Cada sondeo mira las últimas 12 llamadas `Task`/`Agent`, empareja su `meta.json` por `toolUseId`
  y lee el transcript del subagente por offset. Los hooks con `agent_id` solo adelantan ese sondeo;
  la fuente es el transcript, que es lo único con el hilo completo y no se pierde si el daemon
  estaba parado.
- **Protocolo.** `ToolCallItem.subagent` (`SubagentInfo`, campo opcional) lleva `agentId`, las
  últimas 30 herramientas (`SubagentStep`: nombre, `input` reducido a 200 caracteres por campo y
  estado), `toolCount`, `finished`, `durationMs` y `finalText` (hasta 4000 caracteres). No hay
  items nuevos: lo de un subagente se actualiza dentro de la tarjeta del `Task` con `item.update`,
  que no sube el seq, así que no cuenta como sin leer ni dispara avisos de fin de turno. Una app
  antigua ignora el campo y ve la tarjeta de `Task` de siempre.
- **Segundo plano.** Un subagente en segundo plano cierra su `Task` al lanzarlo; el estado lo da
  `finished` del subagente (su `meta.json`, o 15 minutos sin escribir).
- **Permisos.** Siguen como antes: `_surfaceFromHook` corre para los eventos de subagente.

## Leído y sin leer

Una sesión que termina se pinta en azul («sin leer») hasta que se mira, y se mira en
cualquiera de los dos sitios:

herdr-core deja una terminal en `done` aunque ya se haya mirado. Lo visto es la etiqueta
`herdr.seen` de la terminal, con el número del último turno visto: una sesión está sin ver si
está en `done` y su turno es posterior a esa etiqueta.

- **En el PC.** herdr-app escribe la etiqueta al mirar la terminal. Cuando la sesión pasa así a
  vista, el daemon la apunta como vista hasta su último item y lo reparte a las apps (`seenSeq`
  en la sesión y mensaje `seen`).
- **En el móvil.** Con el chat abierto, la app guarda lo visto en el teléfono y se lo dice
  al daemon (`mark_seen`). Si la sesión está sin ver y la app ya ha visto todo, el daemon
  escribe `herdr.seen` (`terminal.label`) y herdr-app la pasa a vista, sin mover el foco.

La lógica está en `daemon/lib/src/seen_sync.dart` y en la parte «visto» de
`daemon/lib/src/session_store.dart`. Lo visto vive en memoria del daemon; si se reinicia,
la app tira de lo que guarda en el teléfono.
