import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:runiverse/core/network/ws_client.dart';
import 'package:runiverse/core/network/ws_message.dart';
import 'package:runiverse/core/utils/kst_time.dart';
import 'package:runiverse/features/session/domain/room_wait_channel.dart';

/// [WsClient] 위에 확정 뒤 대기 계약(`RUNNING_WAIT`·`RUNNING_LEAVE`)을 얹는다.
///
/// ## 재연결하면 `RUNNING_WAIT`을 다시 보낸다
///
/// 서버는 연결을 방에 등록해 대기 알림을 보낸다. 끊겼다 붙은 연결은 새
/// 연결이라 다시 알리지 않으면 `RUNNING_READY`를 못 받는다 — 못 받아도
/// 시작 시각에 출발은 하지만, 그 사이 명단 변화가 안 보인다.
class WsRoomWaitChannel implements RoomWaitChannel {
  WsRoomWaitChannel(
    this._client, {
    this.leaveAckTimeout = const Duration(seconds: 10),
  }) {
    _messages = _client.messages.listen(_onMessage);
    _connections = _client.states.listen(_onState);
  }

  final WsClient _client;

  late final StreamSubscription<WsMessage> _messages;
  late final StreamSubscription<WsConnectionState> _connections;

  final _events = StreamController<WaitEvent>.broadcast();
  final _errors = StreamController<WsErrorCode>.broadcast();

  /// 대기 입장한 방. 재연결 때 `RUNNING_WAIT`을 다시 보내려면 필요하다.
  int? _waitingRoomId;

  /// 나가기를 보낼 방. 붙기 전에 [leave]가 불리면 붙는 순간 보낸다.
  int? _leavingRoomId;

  /// 방금 연결된 것이 재연결인가. 첫 연결에서는 [wait]가 직접 보낸다.
  var _wasConnected = false;

  /// `RUNNING_LEFT`를 기다리는 쪽. 없으면 나가는 중이 아니다.
  Completer<LeaveOutcome>? _leaving;

  /// 나가기 확인을 얼마나 기다리나. **테스트가 갈아 끼운다.**
  final Duration leaveAckTimeout;

  @override
  Stream<WsConnectionState> get states => _client.states;

  @override
  Stream<WaitEvent> get events => _events.stream;

  @override
  Stream<WsErrorCode> get errors => _errors.stream;

  @override
  Future<void> wait(int runningRoomId) async {
    _waitingRoomId = runningRoomId;
    await _client.open();
    _sendWait();
  }

  @override
  Future<LeaveOutcome> leave(int runningRoomId) async {
    final previous = _leaving;
    if (previous != null && !previous.isCompleted) return previous.future;

    // ⚠️ **대기 알림을 더 받지 않는다.** 나가는 사람에게 다시 `RUNNING_WAIT`
    // 을 보내면 서버가 그 연결을 방에 또 등록한다.
    _waitingRoomId = null;
    final waiting = Completer<LeaveOutcome>();
    _leaving = waiting;
    _leavingRoomId = runningRoomId;

    await _client.open();
    // 붙어 있으면 지금 보내고, 아니면 붙는 순간 [_onState]가 보낸다.
    if (_client.isConnected) _sendLeave();

    return waiting.future.timeout(
      leaveAckTimeout,
      onTimeout: () {
        debugPrint('[wait] 나가기 확인이 오지 않았다');
        _leavingRoomId = null;
        return const LeaveUnconfirmed();
      },
    );
  }

  @override
  Future<void> close() async {
    _waitingRoomId = null;
    _leavingRoomId = null;
    if (_leaving?.isCompleted == false) {
      _leaving!.complete(const LeaveUnconfirmed());
    }
    _leaving = null;
    await _messages.cancel();
    await _connections.cancel();
    await _events.close();
    await _errors.close();
    await _client.dispose();
  }

  // ── 안쪽 ──────────────────────────────────────────────────

  void _sendWait() {
    final roomId = _waitingRoomId;
    if (roomId == null) return;
    _client.send(WsMessage(WsEvents.runningWait, {'runningRoomId': roomId}));
  }

  void _sendLeave() {
    final roomId = _leavingRoomId;
    if (roomId == null) return;
    if (_client.send(
      WsMessage(WsEvents.runningLeave, {'runningRoomId': roomId}),
    )) {
      // 한 번 넘겼으면 재연결 때 다시 보내지 않는다. 답을 못 받으면 부른 쪽이
      // [LeaveUnconfirmed]를 보고 다시 부른다 — 서버는 두 번째를
      // `NOT_ROOM_PLAYER`로 답하고, 그것도 나간 것으로 읽는다.
      _leavingRoomId = null;
    }
  }

  void _onState(WsConnectionState state) {
    if (state != WsConnectionState.connected) {
      if (state == WsConnectionState.reconnecting) _wasConnected = true;
      if (state == WsConnectionState.closed && _leaving?.isCompleted == false) {
        // 다시 붙지 않는다(4001·인증). 기다려 봐야 답이 오지 않는다.
        _leaving!.complete(const LeaveUnconfirmed());
      }
      return;
    }
    _sendLeave();
    if (_wasConnected) {
      _wasConnected = false;
      _sendWait();
    }
  }

  void _onMessage(WsMessage message) {
    switch (message.event) {
      case WsEvents.runningWaiting || WsEvents.runningMembersUpdated:
        final members = membersOf(message.data);
        if (members == null) {
          debugPrint('[wait] 읽지 못한 명단을 버렸다 · ${message.event}');
        } else if (!_events.isClosed) {
          debugPrint('[wait] 명단 · ${members.userIds.length}명');
          _events.add(members);
        }

      case WsEvents.runningReady:
        final ready = readyOf(message.data);
        if (ready == null) {
          debugPrint('[wait] 읽지 못한 시작 통지를 버렸다');
        } else if (!_events.isClosed) {
          debugPrint('[wait] 곧 시작 · ${ready.startsInMs}ms');
          _events.add(ready);
        }

      case WsEvents.runningLeft:
        if (_leaving?.isCompleted == false) {
          debugPrint('[wait] 나갔다');
          _leaving!.complete(const LeaveConfirmed());
        }

      case WsEvents.error:
        final code = WsErrorCode.fromWire(message.data['code']);
        final source = message.data['sourceType'];
        debugPrint('[wait] 서버 거절 · $code · $source');

        // ⚠️ **나가기의 거절은 기다리는 쪽에 준다.** 대기 입장의 거절과
        // 같은 코드가 와도 할 일이 다르다 — `sourceType`으로 가린다.
        if (source == WsEvents.runningLeave) {
          if (_leaving?.isCompleted == false) {
            // 이미 참가자가 아니다 = 나갔다(명세 5-C 거부 표).
            _leaving!.complete(
              code == WsErrorCode.notRoomPlayer
                  ? const LeaveConfirmed()
                  : LeaveRejected(code),
            );
          }
          return;
        }
        if (!_errors.isClosed) _errors.add(code);

      default:
        debugPrint('[wait] 다루지 않는 이벤트 · ${message.event}');
    }
  }

  /// 명단을 읽는다. **테스트가 직접 부른다.**
  static WaitMembers? membersOf(Map<String, dynamic> body) {
    final roomId = body['runningRoomId'];
    final players = body['players'];
    if (roomId is! int || players is! List) return null;

    return WaitMembers(
      runningRoomId: roomId,
      userIds: [
        for (final player in players)
          if (player is Map && player['userId'] is String)
            player['userId'] as String,
      ],
      scheduledStartAt: KstTime.parse(body['scheduledStartAt']),
    );
  }

  /// 시작 통지를 읽는다. **테스트가 직접 부른다.**
  static WaitReady? readyOf(Map<String, dynamic> body) {
    final roomId = body['runningRoomId'];
    final startAt = KstTime.parse(body['scheduledStartAt']);
    final startsIn = body['startsInMs'];
    if (roomId is! int || startAt == null || startsIn is! int) return null;

    return WaitReady(
      runningRoomId: roomId,
      scheduledStartAt: startAt,
      // ⚠️ 음수는 0으로 본다. 새면 발사 시각이 시작 시각보다 앞서고 서버가
      // 거절한다.
      startsInMs: startsIn < 0 ? 0 : startsIn,
    );
  }
}
