import 'package:runiverse/core/network/ws_client.dart';
import 'package:runiverse/core/network/ws_message.dart';

/// 확정된 방에서 **출발 전까지** 서버와 주고받는 것 — 러닝 세션 서버(5-C).
///
/// 확정 뒤 대기실은 매칭 SSE가 아니라 러닝 WS로 듣는다. 곧 시작 통지
/// (`RUNNING_READY`)와 명단 변화(`RUNNING_MEMBERS_UPDATED`)가 이 연결로만
/// 온다. 채팅은 그대로 SSE다.
///
/// ## ⚠️ 출발 전에 닫는다
///
/// 러닝 연결([RunningChannel])을 새로 열어 `RUNNING_START`를 보내면 서버가
/// 이 연결을 `4001`로 닫는다. 앱은 4001을 "다른 기기가 이어받았다"로
/// 읽으므로, **러닝 연결을 열기 전에 이것부터 닫는다**(명세 5-C).
abstract interface class RoomWaitChannel {
  Stream<WsConnectionState> get states;

  /// 서버가 보낸 대기 알림. [WaitMembers]·[WaitReady].
  Stream<WaitEvent> get events;

  /// 대기 입장이 거절됐다. **연결은 유지된다.**
  ///
  /// `RUNNING_LEAVE`의 거절은 여기로 오지 않는다 — [leave]가 돌려준다.
  Stream<WsErrorCode> get errors;

  /// 붙어서 `RUNNING_WAIT`을 보낸다. 끊겼다 붙으면 다시 보낸다.
  ///
  /// 같은 방으로 다시 불러도 된다 — 서버가 같은 ack를 다시 준다.
  Future<void> wait(int runningRoomId);

  /// 확정 뒤, 시작 전에 나간다(`RUNNING_LEAVE`).
  ///
  /// 붙어 있지 않으면 붙고 나서 보낸다. 답을 못 받으면 [LeaveUnconfirmed]다.
  Future<LeaveOutcome> leave(int runningRoomId);

  Future<void> close();
}

/// 대기 연결이 받은 알림.
sealed class WaitEvent {
  const WaitEvent(this.runningRoomId);

  final int runningRoomId;
}

/// 남은 참가자 명단 — `RUNNING_WAITING`(ack)·`RUNNING_MEMBERS_UPDATED`.
///
/// **사람은 `userId`만 쓴다.** 이름·사진·페이스는 확정 때 받은 `RoomInfo`가
/// 더 많이 안다. 이 목록은 "누가 남았나"만 정한다(명세 5-C).
class WaitMembers extends WaitEvent {
  const WaitMembers({
    required int runningRoomId,
    required this.userIds,
    this.scheduledStartAt,
  }) : super(runningRoomId);

  /// 끝나지 않은 참가자 전원(본인 포함).
  final List<String> userIds;

  final DateTime? scheduledStartAt;
}

/// 곧 시작한다 — WS로 온 `RUNNING_READY`. 매칭 SSE의 같은 이벤트와 data가 같다.
class WaitReady extends WaitEvent {
  const WaitReady({
    required int runningRoomId,
    required this.scheduledStartAt,
    required this.startsInMs,
  }) : super(runningRoomId);

  final DateTime scheduledStartAt;

  /// 보낸 시점 기준 시작까지 남은 밀리초. 음수는 0으로 눌러 둔다.
  final int startsInMs;
}

/// `RUNNING_LEAVE`의 결과.
sealed class LeaveOutcome {
  const LeaveOutcome();
}

/// 나갔다. `RUNNING_LEFT`를 받았거나, 서버가 이미 참가자로 보지 않는다
/// (`NOT_ROOM_PLAYER` — 답을 못 받고 다시 보낸 경우도 이것이다).
class LeaveConfirmed extends LeaveOutcome {
  const LeaveConfirmed();
}

/// 서버가 거절했다. 코드에 따라 할 일이 다르다.
///
/// - `RUNNING_LEAVE_UNAVAILABLE` — 이미 뛰기 시작했다. 러닝 화면으로.
/// - `INVALID_ROOM_STATE` — 방이 이미 끝났다. 홈으로.
/// - `RUNNING_SESSION_UNAVAILABLE` — 서버가 방을 아직 모른다. 잠시 뒤 다시.
class LeaveRejected extends LeaveOutcome {
  const LeaveRejected(this.code);

  final WsErrorCode code;
}

/// 보내지 못했거나 답이 오지 않았다. 나갔는지 모른다.
class LeaveUnconfirmed extends LeaveOutcome {
  const LeaveUnconfirmed();
}
