import 'dart:convert';

/// WebSocket이 주고받는 봉투.
///
/// ```json
/// { "event": "...", "data": { ... } }
/// ```
///
/// ## ⚠️ 키는 `event`다
///
/// 2차 명세는 `type`이었다. **옛 문서를 보고 만들면 서버가 `MISSING_MESSAGE_TYPE`을
/// 돌려준다** — 이름만 보면 `type`이 맞는 것 같아서 더 헷갈린다.
///
/// ## 내용을 모른다
///
/// 이 클래스는 러닝도, 매칭도 모른다. 봉투만 다루므로 다른 채널이 생겨도 그대로 쓴다.
/// 어떤 `event`가 있고 `data`에 무엇이 드는지는 각 채널이 안다.
class WsMessage {
  const WsMessage(this.event, [this.data = const {}]);

  final String event;

  /// 비어 있을 수 있다. `HEALTH_CHECK`는 `data={}`다.
  final Map<String, dynamic> data;

  String encode() => jsonEncode({'event': event, 'data': data});

  /// 받은 문자열을 봉투로 되돌린다. **모양이 다르면 `null`.**
  ///
  /// 예외를 던지지 않는 이유는, 이상한 메시지 하나 때문에 연결을 끊을 이유가
  /// 없어서다. 서버도 같은 태도다 — `ERROR`를 보내고 연결은 유지한다.
  static WsMessage? decode(Object? raw) {
    if (raw is! String) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final event = decoded['event'];
      if (event is! String || event.isEmpty) return null;
      final data = decoded['data'];
      return WsMessage(event, data is Map<String, dynamic> ? data : const {});
    } on FormatException {
      return null;
    }
  }

  @override
  String toString() => 'WsMessage($event)';
}

/// 서버와 주고받는 event 이름.
///
/// 문자열을 화면·저장소에 흩어 놓지 않는다. 오타는 컴파일러가 못 잡고,
/// 서버는 `UNSUPPORTED_MESSAGE_TYPE`으로만 답한다.
abstract final class WsEvents {
  // ── 공통 ────────────────────────────────────────────────────

  static const healthCheck = 'HEALTH_CHECK';
  static const healthChecked = 'HEALTH_CHECKED';

  /// 서버가 무언가 거절했다. **받아도 연결을 끊지 않는다.**
  static const error = 'ERROR';

  // ── 러닝 ────────────────────────────────────────────────────

  /// 연결 후 보내는 첫 메시지. 최초 진입과 재연결을 구분하지 않는다.
  static const runningStart = 'RUNNING_START';
  static const runningStarted = 'RUNNING_STARTED';

  /// 좌표 10초 배치. **ack가 없다.**
  static const runningLocationUpdate = 'RUNNING_LOCATION_UPDATE';

  /// 파티원 한 명의 진행이 바뀌었다 (S→C). **본인 것은 오지 않는다.**
  static const runningProgressUpdated = 'RUNNING_PROGRESS_UPDATED';

  /// 콤보가 바뀌었다 (S→C). **받는 사람이 낀 관계 전체**를 싣는다.
  static const runningComboUpdated = 'RUNNING_COMBO_UPDATED';

  static const runningPause = 'RUNNING_PAUSE';
  static const runningResume = 'RUNNING_RESUME';

  static const runningFinish = 'RUNNING_FINISH';
  static const runningFinished = 'RUNNING_FINISHED';

  /// 서버 확정 거리가 목표에 모자라다. **종료를 요청한 본인에게만** 온다.
  ///
  /// ⚠️ 오류가 아니다. `forced=false` 를 다시 보내도 또 올 수 있다.
  static const runningGoalPending = 'RUNNING_GOAL_PENDING';

  // ── 확정 뒤 대기 (러닝 세션 서버) ─────────────────────────────

  /// 확정된 방의 대기실에 연결을 등록한다. ack는 [runningWaiting].
  ///
  /// ⚠️ **방 상태를 바꾸지 않는다.** 대기 중 알림([runningReady]·
  /// [runningMembersUpdated])을 받게 할 뿐이다 — 시작은 여전히
  /// [runningStart]가 일으킨다.
  static const runningWait = 'RUNNING_WAIT';

  /// [runningWait]의 ack. 남은 참가자 명단을 싣는다.
  static const runningWaiting = 'RUNNING_WAITING';

  /// 곧 시작한다 (S→C). 매칭 SSE의 같은 이름 이벤트와 data가 같다.
  static const runningReady = 'RUNNING_READY';

  /// 대기 명단이 바뀌었다 (S→C). data는 [runningWaiting]과 같은 모양이다.
  static const runningMembersUpdated = 'RUNNING_MEMBERS_UPDATED';

  /// 확정 뒤, 시작 전에 나간다. ack는 [runningLeft].
  static const runningLeave = 'RUNNING_LEAVE';
  static const runningLeft = 'RUNNING_LEFT';
}

/// `ERROR`의 `code` 12종.
///
/// **대부분은 로그로 끝나지만 넷은 다르다.** 서버가 무엇을 하라고 말해주는
/// 코드들이라 [needsRestart]로 갈라 둔다.
///
/// ⚠️ **모르는 코드는 [unknown]이다.** 그래서 서버가 새 코드를 쓰기 시작하면
/// 앱은 조용히 아무 일도 하지 않는다 — `PAUSE_SEGMENT_DECREASED`가 실제로
/// 그랬다(1.1.1에서 늘었는데 여기 없어 로그조차 남지 않았다).
enum WsErrorCode {
  malformedMessage,
  missingMessageType,
  unsupportedMessageType,
  invalidRequest,

  /// `RUNNING_START` 없이 러닝 중 메시지를 보냈다.
  ///
  /// 형식은 맞지만 서버에 정해진 방이 없다. 재연결 직후 `RUNNING_START`가
  /// 아직 안 닿았는데 좌표가 먼저 나갔을 때 난다.
  runningNotStarted,

  /// 서버가 외부 저장소 장애로 세션을 등록하지 못했다.
  ///
  /// **러닝이 시작되지 않은 상태다.** 명세가 "잠시 뒤 `RUNNING_START`를
  /// 재시도한다"고 정했다.
  runningSessionUnavailable,

  /// 서버가 좌표를 저장하지 못했다. **러닝은 계속된다.**
  ///
  /// ## ⚠️ 그 배치는 다시 보내야 한다
  ///
  /// 예전 주석은 "재연결 겹침이 어차피 다시 보낸다"고 적혀 있었는데
  /// **반만 맞다.** 재연결은 커서를 처음으로 되돌리지만, 연결이 멀쩡한 채로
  /// 저장만 실패하면 그 일은 일어나지 않는다 — 전송기는 소켓에 넘긴 것을
  /// 보낸 것으로 보고 커서를 이미 옮겼다. 한 시간을 달려도 안 끊기면 그
  /// 구간은 **영영 올라가지 않는다.**
  ///
  /// 서버가 `(방, 사람, sequence)`로 중복을 거르므로 겹쳐 보내는 것은 공짜다.
  runningTrackUnavailable,

  /// 배치 안에서 `pauseSegment`가 **순번 순으로 줄어들었다** — 1.1.1 3절.
  ///
  /// ## ⚠️ 이 코드가 오면 그 러닝은 더 기록되지 않는다
  ///
  /// 앱이 매기는 번호는 줄지 않는다(`RunNumbers.mergedWith`). 그래서 이 답은
  /// **서버가 기억하는 번호가 앱이 보낸 것보다 크다**는 뜻이고, 다음 배치도
  /// 같은 이유로 거부된다 — 달리는 동안 아무것도 안 남는다.
  ///
  /// 다시 보내도 같은 답이다. 그래서 알리고 끝내는 길로 간다.
  pauseSegmentDecreased,

  roomNotFound,
  notRoomPlayer,
  invalidRoomState,

  /// 이미 뛰기 시작한 사람이 `RUNNING_LEAVE`를 보냈다.
  ///
  /// ⚠️ **나가기 실패가 아니라 "러닝 중"이라는 뜻이다.** 그만두려면
  /// `RUNNING_FINISH`(`forced=true`)로 끝내야 한다 — 러닝 화면으로 보낸다.
  runningLeaveUnavailable,

  /// 명세에 없는 코드. 서버가 늘렸을 수 있다.
  unknown;

  /// `RUNNING_START`를 **곧바로** 다시 보내야 하는가.
  ///
  /// 서버에 이 사용자의 러닝 세션이 없다는 뜻이라, 다시 보내지 않으면
  /// **그 뒤 좌표가 전부 같은 오류로 거절된다.**
  ///
  /// 재연결 직후 `RUNNING_START`보다 좌표가 먼저 나간 경합이라, 다시 보내면
  /// 대개 그 자리에서 풀린다.
  bool get needsRestart => this == runningNotStarted;

  /// `RUNNING_START`를 **간격을 두고** 다시 보내야 하는가.
  ///
  /// ## ⚠️ 곧바로 다시 보내면 안 되는 이유
  ///
  /// 이쪽은 앱이 이길 수 없는 실패다. 서버가 외부 저장소 장애로 세션을 못
  /// 만들었거나(`RUNNING_SESSION_UNAVAILABLE`), 방이 아직·이미 `RUNNING`이
  /// 아니다(`INVALID_ROOM_STATE`). 곧바로 다시 보내면 같은 답이 오고, 답마다
  /// 다시 보내면 **스스로 증폭한다.**
  ///
  /// 명세도 `RUNNING_SESSION_UNAVAILABLE`을 "잠시 뒤 재시도"로 정했다.
  ///
  /// 부르는 쪽은 보내기 전에 **서버가 아는 상태를 다시 확인해야 한다** —
  /// 방이 이미 끝났으면 몇 번을 보내도 같은 답이다.
  bool get needsDelayedRestart =>
      this == runningSessionUnavailable || this == invalidRoomState;

  static WsErrorCode fromWire(Object? value) => switch (value) {
    'MALFORMED_MESSAGE' => WsErrorCode.malformedMessage,
    'MISSING_MESSAGE_TYPE' => WsErrorCode.missingMessageType,
    'UNSUPPORTED_MESSAGE_TYPE' => WsErrorCode.unsupportedMessageType,
    'INVALID_REQUEST' => WsErrorCode.invalidRequest,
    'RUNNING_NOT_STARTED' => WsErrorCode.runningNotStarted,
    'RUNNING_SESSION_UNAVAILABLE' => WsErrorCode.runningSessionUnavailable,
    'RUNNING_TRACK_UNAVAILABLE' => WsErrorCode.runningTrackUnavailable,
    'PAUSE_SEGMENT_DECREASED' => WsErrorCode.pauseSegmentDecreased,
    'ROOM_NOT_FOUND' => WsErrorCode.roomNotFound,
    'NOT_ROOM_PLAYER' => WsErrorCode.notRoomPlayer,
    'INVALID_ROOM_STATE' => WsErrorCode.invalidRoomState,
    'RUNNING_LEAVE_UNAVAILABLE' => WsErrorCode.runningLeaveUnavailable,
    _ => WsErrorCode.unknown,
  };
}
