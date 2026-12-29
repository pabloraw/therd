import 'dart:async';

import 'package:test/test.dart';
import 'package:therd_daemon/src/herdr_client.dart';
import 'package:therd_daemon/src/seen_sync.dart';
import 'package:therd_daemon/src/session_store.dart';
import 'package:therd_protocol/protocol.dart';

AssistantTextItem text(String id) => AssistantTextItem(
  id: id,
  sessionId: 's',
  seq: 0,
  timestamp: DateTime.utc(2026, 1, 1),
  text: 'x',
);

/// Registro de lo que se marca visto; con [fail], herdr no responde.
class FakeSeen implements SeenIo {
  final marked = <String>[];
  bool fail = false;

  @override
  Future<void> markSeen(String pane) async {
    if (fail) throw HerdrException('unavailable', 'sin herdr');
    marked.add(pane);
  }
}

Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 30));

void main() {
  late SessionStore store;
  late List<StoreEvent> events;

  setUp(() {
    store = SessionStore()..upsertSession('s', paneId: 'p1');
    events = [];
    store.events.listen(events.add);
  });

  group('store', () {
    test('markSeen avanza, no pasa del último seq y avisa', () {
      store.ingest('s', text('a'));
      store.ingest('s', text('b'));
      expect(store.markSeen('s', 1), isTrue);
      expect(store.markSeen('s', 1), isFalse);
      expect(store.markSeen('s', 99), isTrue);
      expect(store.info('s')!.seenSeq, 2);
      expect(events.whereType<SeenChanged>().map((e) => e.seq), [1, 2]);
    });

    test('herdr en idle quiere decir visto en el PC', () {
      store.ingest('s', text('a'));
      store.setHerdrStatus('s', SessionStatus.done);
      expect(store.info('s')!.seenSeq, 0);
      store.setHerdrStatus('s', SessionStatus.idle);
      expect(store.info('s')!.seenSeq, 1);
    });
  });

  group('SeenSync', () {
    late FakeSeen io;
    late SeenSync sync;

    setUp(() {
      io = FakeSeen();
      sync = SeenSync(store: store, io: io, settle: Duration.zero)..start();
      store.ingest('s', text('a'));
      store.ingest('s', text('b'));
    });

    tearDown(() => sync.dispose());

    test('leído en el móvil y terminado sin ver: lo marca', () async {
      store.setHerdrStatus('s', SessionStatus.done);
      sync.fromApp('s', 2);
      await settle();
      expect(io.marked, ['p1']);
      expect(store.info('s')!.seenSeq, 2);
      expect(store.herdrStatusOf('s'), SessionStatus.idle);
    });

    test('si herdr ya la da por vista no toca el PC', () async {
      store.setHerdrStatus('s', SessionStatus.idle);
      sync.fromApp('s', 2);
      await settle();
      expect(io.marked, isEmpty);
    });

    test('si al móvil le falta lo último no toca el PC', () async {
      store.setHerdrStatus('s', SessionStatus.done);
      sync.fromApp('s', 1);
      await settle();
      expect(io.marked, isEmpty);
      expect(store.info('s')!.seenSeq, 1);
    });

    test('ya leído en el móvil y herdr pasa a done después', () async {
      store.setHerdrStatus('s', SessionStatus.working);
      sync.fromApp('s', 2);
      await settle();
      expect(io.marked, isEmpty);
      store.setHerdrStatus('s', SessionStatus.done);
      sync.onHerdrStatus('s', SessionStatus.done);
      await settle();
      expect(io.marked, ['p1']);
    });

    test('dos avisos seguidos marcan una sola vez', () async {
      store.setHerdrStatus('s', SessionStatus.done);
      sync.fromApp('s', 2);
      sync.fromApp('s', 2);
      await settle();
      expect(io.marked, ['p1']);
    });

    test('si herdr falla sigue sin ver y se puede reintentar', () async {
      io.fail = true;
      store.setHerdrStatus('s', SessionStatus.done);
      sync.fromApp('s', 2);
      await settle();
      expect(store.herdrStatusOf('s'), SessionStatus.done);
      io.fail = false;
      sync.fromApp('s', 2);
      await settle();
      expect(io.marked, ['p1']);
    });
  });
}
