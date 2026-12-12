import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:runiverse/core/analytics/analytics.dart';
import 'package:runiverse/features/auth/presentation/auth_provider.dart';
import 'package:runiverse/features/matching/data/sse_match_stream.dart';
import 'package:runiverse/features/chat/domain/chat.dart';
import 'package:runiverse/features/chat/domain/chat_event_bus.dart';
import 'package:runiverse/features/chat/presentation/chat_provider.dart';
import 'package:runiverse/features/matching/domain/match_event.dart';
import 'package:runiverse/features/matching/domain/match_failure.dart';
import 'package:runiverse/features/app_update/presentation/app_update_provider.dart';
import 'package:runiverse/features/matching/domain/match_stream.dart';
import 'package:runiverse/features/matching/domain/room_info.dart';
import 'package:runiverse/features/matching/domain/run_launch.dart';
import 'package:runiverse/features/matching/presentation/match_register_provider.dart';
import 'package:runiverse/core/network/ws_message.dart';
import 'package:runiverse/features/session/domain/room_wait_channel.dart';
import 'package:runiverse/features/session/domain/user_status.dart';
import 'package:runiverse/features/session/presentation/running_connection_provider.dart';
import 'package:runiverse/features/session/presentation/user_status_provider.dart';

/// 대기 입장·나가기를 다시 보내는 간격. 대기 입장은 마지막 값으로 **계속**
/// 보낸다.
///
/// ⚠️ **대기 입장은 포기하지 않는다**(명세 5-C · D-101).
/// `RUNNING_SESSION_UNAVAILABLE`은 확정이 러닝 세션 서버에 아직 닿지 않았다는
/// 뜻이라 몇 초면 풀린다 — 그만두면 출발 통지를 영영 못 받는다.
///
/// **테스트가 갈아 끼운다.** 몇 초씩 실제로 기다리게 할 수 없다.
final roomWaitBackoffProvider = Provider<List<Duration>>(
  (ref) => const [
    Duration(seconds: 1),
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
  ],
);

final matchStreamProvider = Provider<MatchStream>(
  // ⚠️ `dioProvider`를 넘기지 않는다. 이 스트림은 자기 클라이언트를 따로 쓴다.
  (ref) => SseMatchStream(
    ref.watch(tokenStoreProvider),
    ref.watch(tokenRefresherProvider),
  ),
);

/// 지금 속한 매칭방.
class MatchRoomState {
  const MatchRoomState({
    this.room,
    this.connected = false,
    this.failure,
    this.justMatched = false,
    this.ready,
    this.launchAt,
    this.serverOffset = Duration.zero,
  });

  /// 마지막으로 받은 방 정보. `null`이면 속한 방이 없다.
  final RoomInfo? room;

  final bool connected;

  final MatchStreamFailure? failure;

  /// 방금 확정됐는가. **연출을 한 번만 띄우기 위한 것이다.**
  ///
  /// ⚠️ `status == matched`로는 알 수 없다. 입장 스냅샷도 같은 값을 실어 와서,
  /// 앱을 껐다 켤 때마다 다시 축하하게 된다. `MATCH_CONFIRMED`를 받은
  /// 경우만이다([MatchStarted]).
  ///
  /// ⚠️ **그래서 놓칠 수 있다.** 모집 마감 순간에 스트림이 끊겨 있었으면 그
  /// 이벤트가 오지 않고, 다시 붙어서 받는 것은 입장 스냅샷이다. 연출은 없고
  /// 화면은 확정된 방으로 그려진다 — 연동 가이드가 정한 동작이다.
  final bool justMatched;

  /// 마지막으로 받은 시작 통지.
  final RunningReady? ready;

  /// 언제 쏘는가.
  ///
  /// ⚠️ **통지를 받은 순간 + `startsInMs`로 잡는다.** 서버가 시각이 아니라
  /// 간격을 주는 이유가 이것이다 — 기기 시계가 어긋나 있어도 맞는다.
  ///
  /// 통지가 없으면 방의 `scheduledStartAt`을 쓴다. SSE가 끊겼거나 앱이
  /// 백그라운드였으면 이벤트가 오지 않는데, 그렇다고 출발을 포기하지 않는다.
  final DateTime? launchAt;

  /// 서버 시계에서 기기 시계를 뺀 값. **기기가 맞으면 0에 가깝다.**
  ///
  /// ## ⚠️ 기기 시계를 믿지 않는다
  ///
  /// 남은 시간을 `closeAt - DateTime.now()`로 세면 **기기 시계가 틀린 만큼
  /// 거짓이 된다.** 시계가 20시간 뒤처진 기기에서 `모집 마감까지 23:58:26`이
  /// 떴다(실측 2026-10-29, 에뮬레이터). 사용자 설정이나 시간대 오류로 실제
  /// 기기에서도 생긴다.
  ///
  /// `INVITE_ROOM_ENTRANCE`가 `startsInMs`(그 순간 기준 시작까지 남은 밀리초)를
  /// 싣고 오므로, `scheduledStartAt - startsInMs`가 **서버가 말하는 지금**이다.
  /// 그것과 기기 시각의 차를 들고 있다가 남은 시간을 셀 때 더한다 —
  /// `RunningReady.serverNow`와 같은 계산이다.
  ///
  /// ⚠️ **매칭 방은 이 값을 받을 길이 없다.** 입장 스냅샷
  /// (`MATCH_ROOM_ENTRANCE`)에 그런 필드가 없어서 0으로 남는다(지금까지와
  /// 같다). 고치려면 서버가 그 이벤트에 기준 시각을 실어 줘야 한다.
  final Duration serverOffset;

  /// 서버가 말하는 지금. 남은 시간은 **이 값에서** 센다.
  DateTime serverNow(DateTime deviceNow) => deviceNow.add(serverOffset);

  /// 발사 시각을 들고 있는 계산기. 들고 있을 방이 없으면 `null`이다.
  RunLaunch? get launch {
    final at = launchAt ?? room?.scheduledStartAt;
    return at == null ? null : RunLaunch(at);
  }

  MatchRoomState copyWith({
    RoomInfo? room,
    bool? connected,
    MatchStreamFailure? failure,
    bool? justMatched,
    RunningReady? ready,
    DateTime? launchAt,
    Duration? serverOffset,
  }) => MatchRoomState(
    room: room ?? this.room,
    connected: connected ?? this.connected,
    // ⚠️ `??`를 쓰지 않는다. 실패를 **지울** 수 있어야 한다.
    failure: failure,
    justMatched: justMatched ?? this.justMatched,
    ready: ready ?? this.ready,
    launchAt: launchAt ?? this.launchAt,
    serverOffset: serverOffset ?? this.serverOffset,
  );
}

final matchRoomProvider = NotifierProvider<MatchRoomController, MatchRoomState>(
  MatchRoomController.new,
);

/// 매칭 스트림을 들고 있는다.
///
/// ## ⚠️ 화면이 소유하지 않는다
///
/// 홈을 벗어나도 스트림은 살아 있어야 한다. 대기방을 보다가 기록 탭에 다녀오는
/// 사이에 확정 통지가 오는데, 화면에 묶어두면 그걸 놓친다.
///
/// ## 붙을지는 유저 상태가 정한다
///
/// 활성 신청이 없는데 열면 서버가 404로 거절한다. 그래서 [userStatusProvider]를
/// 지켜보다가 대기·확정일 때만 붙는다 — 진입과 포그라운드 복귀에서 그 값이
/// 갱신되므로, 다시 붙는 일도 여기서 저절로 일어난다.
class MatchRoomController extends Notifier<MatchRoomState> {
  StreamSubscription<MatchEvent>? _subscription;

  /// 붙을 때 잡아둔다.
  ///
  /// ⚠️ **`_stop()`에서 `ref.read`를 부르면 안 된다.** provider가 버려진 뒤에도
  /// 닫아야 하는데, 그때는 `ref`가 죽어 있어 `UnmountedRefException`이 난다.
  MatchStream? _stream;

  /// 예약된 재연결. 없으면 `null`.
  Timer? _retry;

  /// 연달아 실패한 횟수. **오래 살아 있던 연결이 닫히면** 0으로 돌아간다.
  int _retryStep = 0;

  /// 간격 상한을 32초로 둔다(`1 << 5`). 모집 대기는 몇 시간짜리라 더 벌리면
  /// 확정 통지를 받기까지 그만큼 늦어진다.
  static const _maxRetryStep = 5;

  /// 마지막으로 붙은 시각. [_scheduleRetry]가 한 번 읽고 비운다.
  DateTime? _connectedAt;

  /// 이만큼 살았으면 **멀쩡했던 연결**로 본다 — 닫힌 이유가 우리 쪽 문제가
  /// 아니므로 간격을 되돌린다.
  ///
  /// ## ⚠️ "이벤트를 받았으니 살아 있다"로 세지 않는다
  ///
  /// 같은 계정은 스트림을 **하나만** 유지한다. 다른 기기에서 붙으면 서버가
  /// 기존 연결을 닫는데, 닫히기 전에 입장 이벤트는 이미 받은 상태다. 그것으로
  /// 간격을 되돌리면 **두 기기가 서로를 닫으며 네트워크 속도로 되풀이한다** —
  /// 한 바퀴마다 상태 조회와 스트림 열기가 양쪽에서 나간다.
  ///
  /// 30분 만료(`match-stream.timeout`)보다 한참 짧게 둔다. 정상 만료는 늘 이
  /// 선을 넘으므로 지금까지처럼 곧바로 다시 붙는다.
  static const _healthyConnection = Duration(minutes: 1);

  // ── 확정 뒤 대기 (러닝 WS) ───────────────────────────────────

  /// 확정된 방의 대기 연결. 출발 전까지만 있다.
  ///
  /// 러닝 세션 서버가 맡은 방은 `RUNNING_READY`·명단 변화를 SSE가 아니라
  /// 이 연결로 보낸다(명세 5-C). 채팅은 그대로 SSE다.
  RoomWaitChannel? _wait;

  /// [_wait]가 대기 입장한 방.
  int? _waitRoomId;

  /// 출발하려고 대기를 내려놓은 방. **그 방으로는 다시 열지 않는다.**
  ///
  /// ⚠️ 러닝 연결이 열린 뒤에 대기 연결이 `RUNNING_WAIT`을 보내면 서버가
  /// **러닝 연결을 4001로 닫는다** — 같은 사용자의 마지막 연결만 남긴다.
  /// 출발 직후에도 SSE가 잠시 살아 있어 확정된 방 통지가 또 올 수 있다.
  int? _launchedRoomId;

  /// 나간 방. 메인 서버의 상태 조회가 몇 초 늦게 따라오므로(명세 5-C
  /// `RUNNING_LEAVE`), 그 사이 옛 값으로 대기실이 되살아나지 않게 막는다.
  int? _leftRoomId;

  /// 대기 입장을 다시 보내는 예약.
  Timer? _waitRetry;
  var _waitAttempt = 0;

  List<Duration> get _waitBackoff => ref.read(roomWaitBackoffProvider);

  @override
  MatchRoomState build() {
    // ⚠️ Riverpod 3은 기본이 auto-dispose다. 보는 화면이 잠깐 없어지는 순간
    // 스트림이 통째로 닫히고, 그사이에 오는 확정 통지를 놓친다.
    ref.keepAlive();
    // ⚠️ `fireImmediately`가 없으면 **이미 지나간 상태를 영영 못 본다.**
    // 상태는 스플래시가 읽고, 이 provider는 그 뒤 `AppShell`이 만들어질 때
    // 생긴다 — 변화만 들으면 앱을 켤 때마다 대기 중인 매칭에 안 붙는다.
    ref.listen(
      userStatusProvider,
      (_, status) => _syncWith(status),
      fireImmediately: true,
    );
    ref.onDispose(() {
      // 타이머는 provider보다 오래 산다. 두면 버려진 뒤에 깨어나 `ref`를 만진다.
      _cancelRetry();
      unawaited(_stop());
      unawaited(_closeWait());
    });
    return const MatchRoomState();
  }

  /// 서버가 아는 상태에 맞춰 붙거나 끊는다.
  void _syncWith(UserStatus? status) {
    // ⚠️ 못 읽었으면 아무것도 하지 않는다. 상태 조회가 한 번 실패했다고 살아
    // 있는 연결을 버리면 그사이에 오는 확정 통지를 놓친다.
    if (status == null) return;

    // ⚠️ **방금 나간 방이면 붙지 않는다.** 메인 반영이 몇 초 늦어 상태 조회가
    // 아직 그 방을 `READY`로 줄 수 있다 — 붙으면 나간 대기실이 되살아난다.
    if (_leftRoomId != null && status.roomId == _leftRoomId) return;

    final wants = switch (status) {
      UserStatusWaiting() => true,
      // 솔로는 SSE를 쓰지 않는다. 맞출 상대가 없어 모집 단계 자체가 없다.
      UserStatusReady(:final isSolo) => !isSolo,
      // 러닝이 시작되면 WebSocket이 맡는다. 스트림은 닫혀 있어야 한다.
      UserStatusRunning() || UserStatusIdle() => false,
    };

    // ⚠️ `fireImmediately`로 **`build()` 도중에** 들어올 수 있다. 그때 state를
    // 건드리면 Riverpod이 막는다. 한 틱 미룬다 — [connect]가 멱등이라 늦어도
    // 두 번 붙지 않는다.
    Future.microtask(() {
      if (!ref.mounted) return;
      if (wants) {
        connect();
      } else {
        unawaited(disconnect());
      }
    });
  }

  /// 붙는다. **이미 붙어 있으면 아무것도 하지 않는다.**
  ///
  /// 신청 응답을 받은 직후에도 부른다 — 유저 상태를 다시 읽기 전에 붙어야
  /// 모집 중 인원 변동을 처음부터 받는다.
  void connect() {
    if (_subscription != null) return;

    final stream = ref.read(matchStreamProvider);
    _stream = stream;

    state = state.copyWith(connected: true, failure: null);
    // 얼마나 살았는지로 재연결 간격을 정한다. [_healthyConnection] 참고.
    _connectedAt = DateTime.now();
    _subscription = stream.connect().listen(
      _onEvent,
      onError: (Object error) {
        final failure = error is MatchStreamException
            ? error.failure
            : MatchStreamFailure.unknown;
        debugPrint('[match] 스트림이 끊겼다 · ${failure.name}');
        unawaited(_stop());
        // ⚠️ 방 정보는 지우지 않는다. 끊겼다고 대기방을 비우면 잠깐의
        // 네트워크 끊김에 사람이 홈으로 튕긴다.
        state = state.copyWith(connected: false, failure: failure);

        // ⚠️ **앱이 낡아 거절당했으면 게이트에 알리고 멈춘다.** 다시 붙어 봐야
        // 같은 403이고, 그동안 사용자는 왜 안 되는지 모른다.
        if (failure == MatchStreamFailure.updateRequired) {
          ref.read(appUpdateProvider.notifier).markRequired();
          return;
        }

        // 다시 로그인해야 하는 것은 기다린다고 풀리지 않는다.
        if (failure != MatchStreamFailure.sessionExpired) _scheduleRetry();
      },
      onDone: () {
        // ⚠️ **서버가 정상으로 닫아도 여기로 온다.** `match-stream.timeout`이
        // 30분이라 몇 시간짜리 모집 대기는 반드시 한 번 이상 끊긴다 — 오류가
        // 아니므로 `onError`가 아니라 이쪽으로 떨어진다.
        debugPrint('[match] 스트림이 닫혔다');
        unawaited(_stop());
        // ⚠️ **`failure`를 그대로 넘긴다.** `copyWith`는 실패를 지울 수 있도록
        // `??`를 쓰지 않는데, 끊김은 `onError` 직후에 `onDone`이 따라온다 —
        // 여기서 빼먹으면 방금 기록한 이유가 곧바로 지워진다.
        state = state.copyWith(connected: false, failure: state.failure);
        _scheduleRetry();
      },
    );
  }

  /// 끊긴 뒤 다시 붙을 준비를 한다.
  ///
  /// ## 바로 붙지 않고 상태부터 다시 읽는다
  ///
  /// 연동 가이드가 정한 순서다 — *"예상치 못하게 연결이 종료되면 상태 조회
  /// API로 현재 상태를 확인한 후 필요한 연결을 복구"*. 끊겨 있는 동안 다른
  /// 기기에서 취소했거나 방이 닫혔을 수 있는데, 그대로 다시 열면 서버가
  /// 404로 거절한다. **무엇이 진행 중인지는 언제나 `/users/me/status`가 정한다.**
  ///
  /// 그래서 재연결 판단이 [_syncWith] 한 곳에 그대로 남는다. 여기는 그것을
  /// 다시 부를 계기만 만든다.
  void _scheduleRetry() {
    // 이미 예약돼 있으면 둔다. `_stop()`과 `onDone`이 겹쳐 두 번 들어올 수 있다.
    if (_retry != null) return;

    // ⚠️ **오래 살았던 연결이 닫힌 것이면 간격을 되돌린다.** 30분 만료가 그
    // 경우다 — 하루 종일 기다리는 동안 간격이 누적되면 재연결이 점점 늦어진다.
    // 반대로 붙자마자 닫힌 것은 되돌리지 않는다([_healthyConnection]).
    //
    // **한 번만 읽는다.** 상태 조회가 실패해 여기로 다시 들어올 때(아래 타이머
    // 안) 같은 연결로 또 되돌리면 간격이 영영 벌어지지 않는다.
    final connectedAt = _connectedAt;
    _connectedAt = null;
    if (connectedAt != null &&
        DateTime.now().difference(connectedAt) >= _healthyConnection) {
      _retryStep = 0;
    }

    // ⚠️ **첫 번은 기다리지 않는다.** 침묵으로 끊김을 판정한 시점에 이미 30초를
    // 쓴 뒤라, 여기서 더 재는 시간은 그대로 갱신 지연에 더해진다. 진짜로 망가진
    // 경우에만 2·4·8초로 간격이 벌어진다.
    final wait = Duration(seconds: _retryStep == 0 ? 0 : 1 << _retryStep);
    if (_retryStep < _maxRetryStep) _retryStep++;

    _retry = Timer(wait, () async {
      _retry = null;
      if (!ref.mounted) return;
      final status = await ref.read(userStatusProvider.notifier).refresh();
      if (!ref.mounted) return;
      // 못 읽었으면 붙을지 알 수 없다. 다음 기회를 만든다.
      if (status == null) {
        _scheduleRetry();
        return;
      }
      _syncWith(status);
    });
  }

  /// 예약된 재연결을 버린다. **의도한 종료가 되살아나지 않게 한다.**
  /// `match_confirmed` 를 남긴 방. 같은 방으로 또 남기지 않는다.
  int? _confirmedLogged;

  void _cancelRetry() {
    _retry?.cancel();
    _retry = null;
    _retryStep = 0;
  }

  void _onEvent(MatchEvent event) {
    switch (event) {
      // ⚠️ **확정 연출을 띄울 유일한 이벤트다.** 모집 마감에 단 한 번 온다
      // (`CloseMatchingHandler`, 인원과 무관하게 1인도 확정이다).
      case MatchStarted(:final room):
        _applyRoom(room, confirmed: true);
      // ⚠️ **입장과 갱신은 축하하지 않는다.** 둘 다 `status: matched`를 실어
      // 올 수 있다 — 확정된 방에 다시 붙으면 입장 스냅샷이 늘 그렇다. 이름이
      // 갈려 있을 뿐 들고 오는 것은 같은 `RoomInfo`라 받는 자리도 같다.
      case MatchRoomEntrance(:final room) || MatchRoomUpdated(:final room):
        _applyRoom(room);
      // ⚠️ **초대 방도 같은 자리로 들어온다.** 이벤트 이름이 둘로 갈려 있을
      // 뿐, 싣고 오는 것은 같은 `RoomInfo`다.
      case InviteRoomEntrance(:final room, :final startsInMs):
        // ⚠️ **`startsInMs`로 서버 시계를 배운다.** 발사 시각은 여전히
        // `RunningReady` 하나가 정한다 — 두 벌이 되면 어긋나는 날 참가자마다
        // 출발이 갈린다. 여기서 쓰는 것은 **남은 시간 표시**뿐이다.
        if (startsInMs != null) {
          final serverNow = room.scheduledStartAt.subtract(
            Duration(milliseconds: startsInMs),
          );
          state = state.copyWith(
            serverOffset: serverNow.difference(DateTime.now()),
          );
        }
        _applyRoom(room);
      case InviteRoomUpdated(:final room):
        _applyRoom(room);
      // ⚠️ **채팅은 들고 있지 않고 흘려보낸다.** 이 provider가 채팅까지 들면
      // 방을 떠난 뒤에도 지난 방의 메시지를 들고 있게 된다. 듣는 쪽이 없으면
      // (홈에 있는 동안) 그냥 버려진다 — [ChatEventBus] 참고.
      case RoomChatSent(:final chat):
        _emitChat(ChatChangeKind.sent, chat);
      case RoomChatEdited(:final chat):
        _emitChat(ChatChangeKind.edited, chat);
      case RoomChatDeleted(:final chat):
        _emitChat(ChatChangeKind.deleted, chat);
      case RunningReady():
        _applyReady(event);
    }
  }

  /// 시작 통지를 들인다. 매칭 SSE로 왔든 대기 연결로 왔든 같다.
  void _applyReady(RunningReady event) {
    // ⚠️ **내 방의 통지인지 먼저 본다.**
    //
    // 이 이벤트 하나가 발사 시각을 통째로 정한다. 남의 방 통지를 그대로
    // 받으면 `startsInMs`가 0(이미 시작 시각이 지난 방)일 때 **받는 즉시**
    // 출발해 버린다 — 내 러닝은 아직 몇 분 남았는데도.
    //
    // 대조 기준은 들고 있는 방, 없으면 상태 조회다. 둘 다 모르면 판단하지
    // 않고 받는다 — 스냅샷보다 이 통지가 먼저 오는 순서가 있을 수 있다.
    final expected =
        state.room?.runningRoomId ?? ref.read(userStatusProvider)?.roomId;
    if (expected != null && expected != event.runningRoomId) {
      debugPrint(
        '[match] 내 방의 시작 통지가 아니다 · 받은 ${event.runningRoomId} · '
        '내 방 $expected',
      );
      return;
    }

    // 받은 순간을 기준으로 발사 시각을 잡는다. `scheduledStartAt`을 그대로
    // 쓰면 기기 시계가 어긋난 만큼 출발이 어긋난다.
    state = state.copyWith(
      ready: event,
      launchAt: DateTime.now().add(Duration(milliseconds: event.startsInMs)),
      failure: null,
    );
  }

  /// 받은 채팅을 채팅 화면으로 흘린다. **어느 방 것인지는 거기서 가린다** —
  /// 방을 옮기는 사이에 지난 방의 채팅이 올라올 수 있는데, 지금 무엇을 그리고
  /// 있는지는 채팅 쪽이 안다.
  void _emitChat(ChatChangeKind kind, Chat chat) =>
      ref.read(chatEventBusProvider).emit(ChatChange(kind, chat));

  /// 방 정보를 들인다. **어느 이벤트로 왔든 같게 다룬다.**
  ///
  /// [confirmed]만 다르다 — `MATCH_CONFIRMED`로 왔다는 뜻이고, 확정 연출은
  /// 그때만 띄운다. 확정된 방에 다시 붙으면 입장 스냅샷이 같은 `MATCHED`를
  /// 실어 오므로, **상태만 보고 판정하면 앱을 켤 때마다 다시 축하한다.**
  void _applyRoom(RoomInfo room, {bool confirmed = false}) {
    // 서버는 **방 평균 페이스 ±30초** 안에 드는 사람만 같은 방에 넣는다
    // (`MatchRoomAssigner.ranked`). 혼자 남는 이유가 대개 이 값이라, 방이
    // 바뀔 때마다 남긴다 — 없으면 "왜 나만 있나"를 로그로 답할 수 없다.
    debugPrint(
      '[match] 방 ${room.runningRoomId} · ${room.status.name} · '
      '${room.players.length}명 · 팀 평균 ${room.teamAveragePaceSecondsPerKm}s/km',
    );

    // ⚠️ **내 방이 아니면 버린다.**
    //
    // 스트림이 남의 방을 보내올 때가 있다 — 2026-09-18 19:52에 방 22를 배정받은
    // 직후 방 18(참가자는 상대 계정 한 명)의 스냅샷이 왔다. 그대로 믿으면 홈이
    // 남의 방을 확정 화면으로 띄우고, 거기서 대기실로 들어가면 엉뚱한 방에
    // 붙는다.
    //
    // `users/me/status`가 말하는 방 번호가 유일한 대조 근거다. 그쪽이 모르면
    // (아직 못 읽었거나 진행 중인 것이 없으면) 판단하지 않고 그냥 받는다 —
    // 신청 직후 상태 조회보다 스냅샷이 먼저 오는 순서가 정상 경로에 있다.
    final mine = ref.read(userStatusProvider)?.roomId;
    if (mine != null && mine != room.runningRoomId) {
      debugPrint('[match] 내 방이 아니다 · 받은 ${room.runningRoomId} · 상태 $mine');
      return;
    }

    // ⚠️ **끝난 방은 현재 방으로 들고 있지 않는다.**
    //
    // 스트림이 옛 방의 마지막 상태를 다시 줄 때가 있다 — 2026-09-18에 새 방에
    // 신청했는데 스냅샷으로 두 시간 전에 끝낸 방이 왔다. 그것을 현재 방으로
    // 저장하면 홈이 "매칭 없음"으로 보이는데, 재신청은 409로 막혀서 빠져나갈
    // 길이 없어진다. 그때도 `users/me/status`는 맞는 값(확정)을 줬다.
    //
    // 무시만 하고 **연결은 끊지 않는다.** 끊으면 상태가 확정이라 곧바로 다시
    // 붙고, 같은 스냅샷을 또 받아 되풀이가 된다. 화면은 상태 조회가 이끈다.
    if (room.status == RoomStatus.finished) return;

    // ⚠️ **나간 방은 받지 않는다.** 메인 반영이 늦어 SSE가 그 방을 아직
    // 확정으로 실어 올 수 있다([_leftRoomId]).
    if (room.runningRoomId == _leftRoomId) return;

    // ⚠️ **명단은 대기 연결이 정본이다.** 확정 뒤 나간 사람은 러닝 세션
    // 서버가 먼저 알고, 메인(SSE)은 몇 초 뒤에 따라온다 — 그 사이 SSE 갱신이
    // 나간 사람을 되살리지 않게 거른다.
    room = _withWaitMembers(room);

    if (room.status == RoomStatus.cancelled) {
      // 참가자가 모두 빠졌다. 들고 있을 방이 없다.
      unawaited(disconnect());
      return;
    }

    // ⚠️ 방이 바뀌면 **발사 시각을 버린다.** 옛 방의 통지로 잡아 둔 시각을
    // 그대로 들고 있으면 새 방의 출발이 그만큼 어긋난다 — `copyWith`는 `??`라
    // 한 번 들어간 값이 저절로 지워지지 않는다.
    final movedRoom =
        state.room != null && state.room!.runningRoomId != room.runningRoomId;

    // ⚠️ **초대 방은 확정 연출도, 집계도 없다.** 모집 마감이 `status: matched`로
    // 오는데(별도 마감 이벤트가 없다) 그것을 확정으로 읽으면 **마감에 축하가
    // 터진다** — 매칭이 성사된 것이 아니라 더 들어올 자리가 닫힌 것뿐이다.
    final celebrates = room.type != RoomType.invite;

    // ⚠️ **`status`도 함께 본다.** 이름만 믿지 않는다 — 축하할 것은 확정된
    // 방뿐이다.
    final justMatched =
        celebrates && confirmed && room.status == RoomStatus.matched;

    // ⚠️ **집계는 `justMatched`를 따르지 않는다.** 그쪽은 확정 이벤트를 받은
    // 경우만인데, 앱이 백그라운드였으면 그 이벤트가 오지 않는다 — 연출은 못
    // 띄워도 성사는 성사라, 확정된 방을 **어느 이벤트로 알았든** 센다.
    //
    // 대신 **방마다 한 번만** 남긴다. 확정된 방은 입장·갱신 통지를 계속 받고,
    // 올 때마다 남기면 한 번의 성사가 여러 번으로 세어진다.
    //
    // ⚠️ **초대 방은 집계하지 않는다.** 매칭 퍼널 지표라, 직접 골라 모은 방이
    // 섞이면 성사율이 거짓이 된다.
    //
    // ⚠️ **혼자 남은 방은 실패로 센다.** 서버는 상대를 못 찾은 방도 1인으로
    // 확정한다 — 확정으로 세면 성사율이 부풀려진다.
    //
    // ⚠️ **명단이 비었으면 아직 세지 않는다.** 비어 있는 것은 "혼자"가 아니라
    // "모른다"다(`RoomInfo.fromStatus`의 대타 방). 번호도 남기지 않아서, 명단이
    // 실린 통지가 오면 그때 센다.
    if (celebrates &&
        room.status == RoomStatus.matched &&
        room.players.isNotEmpty &&
        _confirmedLogged != room.runningRoomId) {
      _confirmedLogged = room.runningRoomId;
      final analytics = ref.read(analyticsProvider);
      final distance = room.targetDistanceMeters;
      unawaited(
        room.players.length == 1
            ? analytics.matchFailed(
                distanceMeters: distance,
                slotStartAt: room.scheduledStartAt,
              )
            : analytics.matchConfirmed(
                distanceMeters: distance,
                slotStartAt: room.scheduledStartAt,
              ),
      );
    }

    state = movedRoom
        // `copyWith`로는 못 지운다(`??`). 새 방이면 통째로 다시 세운다.
        ? MatchRoomState(
            room: room,
            connected: state.connected,
            justMatched: justMatched || state.justMatched,
          )
        : state.copyWith(
            room: room,
            justMatched: justMatched || state.justMatched,
            failure: null,
          );

    // 확정됐으면 러닝 WS에 대기 입장한다. 출발 통지가 그쪽으로만 온다.
    _syncWait(room);
  }

  // ── 확정 뒤 대기 ──────────────────────────────────────────────

  /// 대기 연결이 마지막으로 준 명단. [_waitRoomId]의 것이다.
  List<String>? _waitMembers;

  /// 확정된 방이면 대기 연결을 연다. **방마다 한 번.**
  void _syncWait(RoomInfo room) {
    final roomId = room.runningRoomId;
    if (room.status != RoomStatus.matched) return;
    if (roomId == _launchedRoomId || roomId == _leftRoomId) return;
    if (_wait != null && _waitRoomId == roomId) return;
    unawaited(_openWait(roomId));
  }

  Future<void> _openWait(int roomId) async {
    await _closeWait();
    if (!ref.mounted) return;

    debugPrint('[match] 방 $roomId 대기 입장');
    final channel = ref.read(roomWaitChannelFactoryProvider)(_waitToken);
    _wait = channel;
    _waitRoomId = roomId;
    _waitMembers = null;
    _waitAttempt = 0;
    channel.events.listen(_onWaitEvent);
    channel.errors.listen(_onWaitError);
    await channel.wait(roomId);
  }

  /// 대기 연결에 넘기는 토큰. 러닝 연결과 같은 법으로 읽는다.
  Future<String?> _waitToken({bool refresh = false}) async {
    if (refresh) return ref.read(tokenRefresherProvider).refresh();
    return (await ref.read(tokenStoreProvider).read()).accessToken;
  }

  void _onWaitEvent(WaitEvent event) {
    if (!ref.mounted || event.runningRoomId != _waitRoomId) return;
    switch (event) {
      case WaitReady(:final scheduledStartAt, :final startsInMs):
        _applyReady(
          RunningReady(
            runningRoomId: event.runningRoomId,
            scheduledStartAt: scheduledStartAt,
            startsInMs: startsInMs,
          ),
        );
      case WaitMembers(:final userIds):
        _waitAttempt = 0;
        _waitMembers = userIds;
        final room = state.room;
        if (room != null && room.runningRoomId == event.runningRoomId) {
          state = state.copyWith(room: _withWaitMembers(room));
        }
    }
  }

  void _onWaitError(WsErrorCode code) {
    if (!ref.mounted) return;
    switch (code) {
      // 확정이 러닝 세션 서버에 아직 안 닿았다. 간격을 두고 다시 보낸다.
      case WsErrorCode.runningSessionUnavailable:
        _scheduleWaitRetry();
      // 이 방에 더는 내 자리가 없다. 상태를 다시 읽으면 홈으로 간다.
      case WsErrorCode.notRoomPlayer || WsErrorCode.invalidRoomState:
        debugPrint('[match] 대기 입장이 거절됐다 · $code · 상태를 다시 읽는다');
        unawaited(_closeWait());
        unawaited(ref.read(userStatusProvider.notifier).refresh());
      default:
        break;
    }
  }

  void _scheduleWaitRetry() {
    if (_waitRetry != null) return;
    final roomId = _waitRoomId;
    if (roomId == null) return;
    final wait = _waitBackoff[_waitAttempt.clamp(0, _waitBackoff.length - 1)];
    _waitAttempt++;
    debugPrint('[match] 서버가 방을 아직 모른다 · $wait 뒤 다시 대기 입장');
    _waitRetry = Timer(wait, () {
      _waitRetry = null;
      final channel = _wait;
      if (!ref.mounted || channel == null || _waitRoomId != roomId) return;
      unawaited(channel.wait(roomId));
    });
  }

  /// 대기 연결이 준 명단으로 [room]의 참가자를 거른다. 팀 평균도 다시 센다.
  ///
  /// ⚠️ **이름·사진·페이스는 `RoomInfo`의 것을 쓴다.** 대기 명단은 누가
  /// 남았는지만 정한다(명세 5-C). 명단이 비어 있는 대타 방은 건드리지 않는다
  /// — 비어 있는 것은 "아무도 없다"가 아니라 "모른다"다.
  RoomInfo _withWaitMembers(RoomInfo room) {
    final members = _waitMembers;
    if (members == null ||
        room.runningRoomId != _waitRoomId ||
        room.players.isEmpty) {
      return room;
    }
    final kept = [
      for (final player in room.players)
        if (members.contains(player.userId)) player,
    ];
    if (kept.length == room.players.length) return room;

    final paces = [
      for (final player in kept)
        if (player.averagePaceSecondsPerKm != null)
          player.averagePaceSecondsPerKm!,
    ];
    return RoomInfo(
      runningRoomId: room.runningRoomId,
      status: room.status,
      scheduledStartAt: room.scheduledStartAt,
      players: kept,
      type: room.type,
      closeAt: room.closeAt,
      targetDistanceMeters: room.targetDistanceMeters,
      teamAveragePaceSecondsPerKm: paces.isEmpty
          ? null
          : (paces.reduce((a, b) => a + b) / paces.length).round(),
      invitations: room.invitations,
    );
  }

  /// 출발 직전에 부른다. **대기 연결을 닫고, 그 방으로는 다시 열지 않는다.**
  ///
  /// ⚠️ **러닝 연결을 열기 전에 끝나야 한다.** 둘이 겹치면 서버가 먼저 연
  /// 쪽을 4001로 닫는데, 앱은 4001을 "다른 기기가 이어받았다"로 읽는다
  /// (명세 5-C).
  Future<void> releaseWaitForLaunch(int runningRoomId) async {
    _launchedRoomId = runningRoomId;
    await _closeWait();
  }

  Future<void> _closeWait() async {
    _waitRetry?.cancel();
    _waitRetry = null;
    final channel = _wait;
    _wait = null;
    _waitRoomId = null;
    _waitMembers = null;
    await channel?.close();
  }

  /// 확정 연출을 띄운 뒤에 부른다. 같은 확정으로 두 번 축하하지 않는다.
  void consumeMatched() {
    if (!state.justMatched) return;
    state = state.copyWith(justMatched: false);
  }

  /// 매칭에서 빠진다. 성공했으면 `true`.
  ///
  /// ## 화면이 아니라 여기에 둔다
  ///
  /// 나가기를 누를 수 있는 곳이 둘이다 — 모집 중에는 홈 히어로, 확정 뒤에는
  /// 로비. **같은 순서를 두 화면이 각자 적으면 언젠가 한쪽만 고쳐진다.**
  /// 물어보는 방식(다이얼로그 문구)은 화면마다 다르므로 그쪽에 남긴다.
  ///
  /// ⚠️ **순서가 정해져 있다.** 서버에 취소를 알리고 → 스트림을 닫고 →
  /// 상태를 다시 읽는다. 스트림을 남겨두면 서버가 닫기 전까지 지난 방의
  /// 이벤트가 계속 올라온다.
  Future<bool> leave() async {
    // ⚠️ **보내기 전에 잡는다.** 취소를 기다리는 사이 통지가 와서 방이 바뀔
    // 수 있다 — 누른 순간의 단계를 센다.
    final leaving = state.room;
    final stage = _cancelStage(leaving);

    // ⚠️ **확정된 방은 REST로 나갈 수 없다.** 러닝 세션 서버가 맡은 뒤로는
    // `409 MATCH_LEAVE_UNAVAILABLE`이 온다 — 처음부터 러닝 WS로 나간다.
    if (leaving != null && leaving.status == RoomStatus.matched) {
      return _leaveConfirmed(leaving.runningRoomId, leaving, stage);
    }

    try {
      await ref.read(matchRepositoryProvider).cancel();
      // ⚠️ 여기서만 남긴다. 아래 `nothingToCancel` 은 **이미 취소된 것**이라
      // 거기서도 남기면 한 번의 취소가 두 번 세어진다.
      _logCancel(leaving, stage);
    } on MatchException catch (error) {
      // ⚠️ **누른 사이에 확정됐다.** 모집 중에 보냈는데 서버에 닿기 전에
      // 마감됐으면 이 답이 온다 — 같은 나가기를 러닝 WS로 다시 보낸다(5-A).
      if (error.failure == MatchFailure.leaveUnavailable) {
        final roomId =
            leaving?.runningRoomId ?? ref.read(userStatusProvider)?.roomId;
        if (roomId != null) return _leaveConfirmed(roomId, leaving, stage);
        await ref.read(userStatusProvider.notifier).refresh();
        return false;
      }
      // 러닝이 이미 시작됐다 — 나가지 못한 것이 맞지만, 여기서 할 일은
      // 재시도가 아니라 **앱이 늦게 아는 상태를 따라잡는 것**이다. 다시 읽으면
      // `RUNNING`이 올라오고 화면이 러닝으로 옮겨간다.
      if (error.failure == MatchFailure.alreadyStarted) {
        debugPrint('[match] 이미 시작한 러닝이다 · 상태를 다시 읽는다');
        await ref.read(userStatusProvider.notifier).refresh();
        return false;
      }
      // 취소할 것이 없다는 답은 실패가 아니다. 이미 원하던 상태다 —
      // 다른 기기에서 먼저 나갔거나 서버가 방을 닫은 뒤다.
      if (error.failure != MatchFailure.nothingToCancel) {
        debugPrint('[match] 나가지 못했다 · ${error.failure.name}');
        return false;
      }
    }

    await disconnect();
    if (!ref.mounted) return true;
    // 그 방과의 관계가 끝났다. 남겨두면 다음 신청 때 지난 번호를 들고 있다.
    await ref.read(matchRoomStoreProvider).clear();
    if (!ref.mounted) return true;
    await ref.read(userStatusProvider.notifier).refresh();
    return true;
  }

  /// 확정된 방에서 나간다 — 러닝 WS `RUNNING_LEAVE`(명세 5-C).
  ///
  /// 대기 연결이 붙어 있으면 그것으로, 없으면 나가기용 연결을 잠깐 연다.
  ///
  /// ## 거절마다 할 일이 다르다
  ///
  /// - 서버가 방을 아직 모른다(`RUNNING_SESSION_UNAVAILABLE`)·답이 없다 —
  ///   잠시 뒤 다시 보낸다. 두 번째가 이미 나간 뒤에 닿으면 `NOT_ROOM_PLAYER`
  ///   인데, 채널이 그것을 나간 것으로 읽는다.
  /// - 방이 이미 끝났다(`INVALID_ROOM_STATE`) — 나간 것과 같다. 홈으로.
  /// - 이미 뛰기 시작했다(`RUNNING_LEAVE_UNAVAILABLE`) — 상태를 다시 읽으면
  ///   `RUNNING`이 올라오고 화면이 러닝으로 옮겨간다. 그만두려면 러닝
  ///   화면에서 끝낸다.
  Future<bool> _leaveConfirmed(
    int roomId,
    RoomInfo? leaving,
    String stage,
  ) async {
    final attached = _waitRoomId == roomId ? _wait : null;
    final channel =
        attached ?? ref.read(roomWaitChannelFactoryProvider)(_waitToken);

    LeaveOutcome outcome = const LeaveUnconfirmed();
    try {
      for (var attempt = 0; attempt < _leaveAttempts; attempt++) {
        outcome = await channel.leave(roomId);
        final retry =
            outcome is LeaveUnconfirmed ||
            (outcome is LeaveRejected &&
                outcome.code == WsErrorCode.runningSessionUnavailable);
        if (!retry || attempt == _leaveAttempts - 1) break;
        await Future<void>.delayed(
          _waitBackoff[attempt.clamp(0, _waitBackoff.length - 1)],
        );
      }
    } finally {
      if (attached == null) await channel.close();
    }
    if (!ref.mounted) return false;

    switch (outcome) {
      case LeaveConfirmed():
        _logCancel(leaving, stage);
      case LeaveRejected(code: WsErrorCode.invalidRoomState):
        debugPrint('[match] 방이 이미 닫혔다 · 나간 것으로 본다');
      case LeaveRejected(code: WsErrorCode.runningLeaveUnavailable):
        debugPrint('[match] 이미 뛰기 시작했다 · 상태를 다시 읽는다');
        await ref.read(userStatusProvider.notifier).refresh();
        return false;
      case LeaveRejected() || LeaveUnconfirmed():
        debugPrint('[match] 나가지 못했다 · $outcome');
        return false;
    }

    _leftRoomId = roomId;
    await disconnect();
    if (!ref.mounted) return true;
    await ref.read(matchRoomStoreProvider).clear();
    await _refreshUntilLeft(roomId);
    return true;
  }

  /// 나가기를 몇 번까지 보내나. 넘으면 실패로 돌려준다 — 사용자가 다시 누른다.
  static const _leaveAttempts = 4;

  /// 상태 조회가 나간 방을 놓을 때까지 다시 읽는다.
  ///
  /// ⚠️ **메인 반영은 몇 초 뒤다**(명세 5-C). 한 번만 읽으면 홈이 나간 방을
  /// 확정으로 다시 그린다. 1초 간격으로 몇 번 읽고, 그래도 남아 있으면
  /// 다음 포그라운드 복귀가 맡는다.
  Future<void> _refreshUntilLeft(int roomId) async {
    for (var attempt = 0; attempt < 6; attempt++) {
      if (!ref.mounted) return;
      final status = await ref.read(userStatusProvider.notifier).refresh();
      if (status != null && status.roomId != roomId) return;
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }

  void _logCancel(RoomInfo? leaving, String stage) => unawaited(
    ref
        .read(analyticsProvider)
        .matchCancel(
          stage: stage,
          distanceMeters: leaving?.targetDistanceMeters,
          slotStartAt: leaving?.scheduledStartAt,
        ),
  );

  /// `match_cancel` 의 `cancel_stage`. 값의 뜻은 `Analytics.matchCancel` 참조.
  ///
  /// 확정 판정은 `match_confirmed`·`match_failed` 와 같다([_applyRoom]) —
  /// 둘이 어긋나면 "실패한 방에서 확정 후 취소"가 생긴다.
  static String _cancelStage(RoomInfo? room) => switch (room) {
    null => 'unknown',
    RoomInfo(status: RoomStatus.matching) => 'waiting',
    RoomInfo(status: RoomStatus.matched, :final players) when players.isEmpty =>
      'unknown',
    RoomInfo(status: RoomStatus.matched, :final players)
        when players.length == 1 =>
      'alone',
    RoomInfo(status: RoomStatus.matched) => 'confirmed',
    _ => 'unknown',
  };

  /// 끊고 방을 비운다. 취소·나가기·방 취소에서 부른다.
  Future<void> disconnect() async {
    // ⚠️ **예약을 먼저 버린다.** 나가기 직전에 끊김이 있었으면 재연결이 예약돼
    // 있는데, 그대로 두면 나간 뒤에 살아나 없는 방에 붙으려 든다.
    _cancelRetry();
    await _stop();
    await _closeWait();
    // ⚠️ 닫는 동안 provider가 버려졌을 수 있다. 그때 state를 건드리면 던진다.
    if (!ref.mounted) return;
    state = const MatchRoomState();
  }

  Future<void> _stop() async {
    final subscription = _subscription;
    _subscription = null;
    // ⚠️ 해지를 기다리지 않는다. 브로드캐스트 스트림의 `cancel()`이 언제
    // 끝나는지는 우리가 통제하지 못하는데, 그걸 기다리다 **닫기 자체가 뒤로
    // 밀린다.** 닫는 것이 목적이고 해지는 그 부수 효과다.
    unawaited(subscription?.cancel());

    final stream = _stream;
    _stream = null;
    await stream?.close();
  }
}
