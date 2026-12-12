import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:runiverse/core/network/ws_client.dart';
import 'package:runiverse/core/network/ws_message.dart';
import 'package:runiverse/features/session/data/ws_room_wait_channel.dart';
import 'package:runiverse/features/session/domain/room_wait_channel.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// 확정 뒤 대기 계약 — `RUNNING_WAIT`·`RUNNING_LEAVE`(명세 5-C).
///
/// 진짜 소켓을 열지 않는다. `WsClient`에 가짜 채널을 끼우고 인코딩까지
/// 진짜 경로로 돌린다(`ws_running_channel_test`와 같은 방식).
void main() {
  const roomId = 125;

  late _FakeChannel socket;
  late WsClient client;
  late WsRoomWaitChannel channel;

  setUp(() {
    client = WsClient(
      url: 'ws://example.test/ws',
      token: ({bool refresh = false}) async => 'token',
      healthCheckInterval: const Duration(hours: 1),
      connect: (url, token) => socket = _FakeChannel(),
    );
    channel = WsRoomWaitChannel(
      client,
      leaveAckTimeout: const Duration(milliseconds: 80),
    );
  });

  tearDown(() => channel.close());

  List<String> sentEvents() => [
    for (final raw in socket.sent) jsonDecode(raw)['event'] as String,
  ];

  Map<String, dynamic> lastData() =>
      (jsonDecode(socket.sent.last) as Map<String, dynamic>)['data']
          as Map<String, dynamic>;

  Future<void> receive(String event, [Map<String, dynamic> data = const {}]) {
    socket.emit(jsonEncode({'event': event, 'data': data}));
    return Future<void>.delayed(Duration.zero);
  }

  group('대기 입장', () {
    test('붙으면 RUNNING_WAIT을 보낸다', () async {
      await channel.wait(roomId);

      expect(sentEvents(), ['RUNNING_WAIT']);
      expect(lastData()['runningRoomId'], roomId);
    });

    test('ack의 명단을 userId 목록으로 흘린다', () async {
      await channel.wait(roomId);
      final next = channel.events.first;

      await receive('RUNNING_WAITING', {
        'runningRoomId': roomId,
        'scheduledStartAt': '2026-12-13T19:00:00',
        'targetDistanceMeters': 5000,
        'players': [
          {'userId': 'u-1', 'nickname': '완두콩', 'profileImageUrl': null},
          {'userId': 'u-2', 'nickname': '강낭콩', 'profileImageUrl': null},
        ],
      });

      final event = await next;
      expect(event, isA<WaitMembers>());
      expect((event as WaitMembers).userIds, ['u-1', 'u-2']);
    });

    test('명단 변화도 같은 모양으로 흘린다', () async {
      await channel.wait(roomId);
      final next = channel.events.first;

      await receive('RUNNING_MEMBERS_UPDATED', {
        'runningRoomId': roomId,
        'players': [
          {'userId': 'u-1'},
        ],
      });

      expect(((await next) as WaitMembers).userIds, ['u-1']);
    });

    test('WS로 온 RUNNING_READY를 흘린다', () async {
      await channel.wait(roomId);
      final next = channel.events.first;

      await receive('RUNNING_READY', {
        'runningRoomId': roomId,
        'scheduledStartAt': '2026-12-13T19:00:00',
        'startsInMs': 10000,
      });

      final ready = (await next) as WaitReady;
      expect(ready.runningRoomId, roomId);
      expect(ready.startsInMs, 10000);
    });

    test('⚠️ 음수 startsInMs는 0으로 본다', () {
      final ready = WsRoomWaitChannel.readyOf({
        'runningRoomId': roomId,
        'scheduledStartAt': '2026-12-13T19:00:00',
        'startsInMs': -300,
      });

      expect(ready?.startsInMs, 0);
    });

    test('대기 입장 거절은 오류로 흘린다', () async {
      await channel.wait(roomId);
      final next = channel.errors.first;

      await receive('ERROR', {
        'code': 'RUNNING_SESSION_UNAVAILABLE',
        'sourceType': 'RUNNING_WAIT',
      });

      expect(await next, WsErrorCode.runningSessionUnavailable);
    });
  });

  group('나가기', () {
    test('RUNNING_LEFT를 받으면 나간 것이다', () async {
      await channel.wait(roomId);
      final outcome = channel.leave(roomId);
      await Future<void>.delayed(Duration.zero);

      expect(sentEvents().last, 'RUNNING_LEAVE');
      expect(lastData()['runningRoomId'], roomId);
      await receive('RUNNING_LEFT');

      expect(await outcome, isA<LeaveConfirmed>());
    });

    test('⚠️ NOT_ROOM_PLAYER는 이미 나간 것이다', () async {
      // 답을 못 받고 다시 보낸 경우가 이것이다(명세 5-C 거부 표).
      final outcome = channel.leave(roomId);
      await Future<void>.delayed(Duration.zero);
      await receive('ERROR', {
        'code': 'NOT_ROOM_PLAYER',
        'sourceType': 'RUNNING_LEAVE',
      });

      expect(await outcome, isA<LeaveConfirmed>());
    });

    test('⚠️ 이미 뛰기 시작했으면 거절로 돌려준다', () async {
      final outcome = channel.leave(roomId);
      await Future<void>.delayed(Duration.zero);
      await receive('ERROR', {
        'code': 'RUNNING_LEAVE_UNAVAILABLE',
        'sourceType': 'RUNNING_LEAVE',
      });

      final result = await outcome;
      expect(result, isA<LeaveRejected>());
      expect(
        (result as LeaveRejected).code,
        WsErrorCode.runningLeaveUnavailable,
      );
    });

    test('⚠️ 나가기 거절은 대기 오류 스트림으로 새지 않는다', () async {
      // 같은 코드라도 대기 입장의 거절과 할 일이 다르다.
      final errors = <WsErrorCode>[];
      channel.errors.listen(errors.add);
      final outcome = channel.leave(roomId);
      await Future<void>.delayed(Duration.zero);
      await receive('ERROR', {
        'code': 'INVALID_ROOM_STATE',
        'sourceType': 'RUNNING_LEAVE',
      });

      await outcome;
      expect(errors, isEmpty);
    });

    test('답이 없으면 모른다고 돌려준다', () async {
      final outcome = await channel.leave(roomId);

      expect(outcome, isA<LeaveUnconfirmed>());
    });
  });
}

class _FakeChannel implements WebSocketChannel {
  final _incoming = StreamController<dynamic>.broadcast();
  final _sink = _FakeSink();

  List<String> get sent => _sink.sent;

  @override
  Future<void> get ready => Future<void>.value();

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  WebSocketSink get sink => _sink;

  @override
  int? get closeCode => null;

  void emit(String raw) => _incoming.add(raw);

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}

class _FakeSink implements WebSocketSink {
  final sent = <String>[];

  @override
  void add(dynamic data) => sent.add(data as String);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}

  @override
  Object? noSuchMethod(Invocation invocation) => null;
}
