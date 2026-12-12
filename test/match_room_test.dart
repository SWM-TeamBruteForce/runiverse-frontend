import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:runiverse/core/analytics/analytics.dart';
import 'package:runiverse/core/analytics/fake_analytics.dart';
import 'package:runiverse/core/storage/match_room_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runiverse/features/matching/data/fake_match_repository.dart';
import 'package:runiverse/features/matching/data/fake_match_stream.dart';
import 'package:runiverse/features/matching/domain/match_failure.dart';
import 'package:runiverse/features/matching/presentation/match_register_provider.dart';
import 'package:runiverse/features/matching/domain/match_event.dart';
import 'package:runiverse/features/matching/domain/match_stream.dart';
import 'package:runiverse/features/matching/domain/room_info.dart';
import 'package:runiverse/features/matching/presentation/match_room_provider.dart';
import 'package:runiverse/features/session/data/fake_user_status_repository.dart';
import 'package:runiverse/features/session/domain/user_status.dart';
import 'package:runiverse/features/session/domain/user_status_repository.dart';
import 'package:runiverse/features/session/presentation/user_status_provider.dart';
import 'package:runiverse/features/session/presentation/running_connection_provider.dart';

import 'package:runiverse/core/network/ws_message.dart';
import 'package:runiverse/features/session/domain/room_wait_channel.dart';

import 'fake_room_wait_channel.dart';

/// 매칭 스트림을 **언제 붙이고 언제 끊는가.**
///
/// 활성 신청이 없는데 열면 서버가 404로 거절하고, 붙어야 할 때 안 붙으면
/// 확정 통지를 영영 못 받아 출발 시각을 지나친다. 그 판정이 여기 있다.
void main() {
  final startAt = DateTime(2026, 9, 15, 19);

  RoomInfo room(RoomStatus status, {int players = 2}) => RoomInfo(
    runningRoomId: 125,
    status: status,
    scheduledStartAt: startAt,
    players: [
      for (var i = 0; i < players; i++)
        RoomPlayer(userId: 'u-$i', nickname: '러너$i', isDeleted: false),
    ],
  );

  /// 같은 모양의 초대 방. `type`만 다르다.
  RoomInfo inviteRoom(RoomStatus status, {int players = 2}) => RoomInfo(
    runningRoomId: 125,
    type: RoomType.invite,
    status: status,
    scheduledStartAt: startAt,
    players: [
      for (var i = 0; i < players; i++)
        RoomPlayer(userId: 'u-$i', nickname: '러너$i', isDeleted: false),
    ],
  );

  /// 컨테이너와 가짜 스트림을 함께 만든다.
  ({
    ProviderContainer container,
    FakeMatchStream stream,
    FakeUserStatusRepository statuses,
    FakeAnalytics analytics,
  })
  build() {
    final stream = FakeMatchStream();
    final statuses = FakeUserStatusRepository();
    final analytics = FakeAnalytics();
    final container = ProviderContainer(
      overrides: [
        analyticsProvider.overrideWithValue(analytics),
        matchStreamProvider.overrideWithValue(stream),
        roomWaitChannelFactoryProvider.overrideWithValue(
          (_) => FakeRoomWaitChannel(),
        ),
        userStatusRepositoryProvider.overrideWithValue(statuses),
      ],
    );
    addTearDown(container.dispose);
    // provider를 세워야 유저 상태를 지켜보기 시작한다.
    container.read(matchRoomProvider);
    return (
      container: container,
      stream: stream,
      statuses: statuses,
      analytics: analytics,
    );
  }

  group('언제 붙는가', () {
    test('처음에는 붙지 않는다', () {
      final app = build();

      expect(app.stream.connects, 0);
    });

    test('⚠️ 이미 대기 중인 상태로 앱을 켜도 붙는다', () async {
      // 상태는 스플래시가 읽고 이 provider는 그 뒤에 생긴다. 변화만 들으면
      // 이미 지나간 값을 영영 못 봐서, 켤 때마다 대기 중인 매칭에 안 붙는다.
      final stream = FakeMatchStream();
      final statuses = FakeUserStatusRepository(
        status: UserStatusWaiting(
          runningRoomId: 125,
          type: RoomType.match,
          scheduledStartAt: startAt,
        ),
      );
      final container = ProviderContainer(
        overrides: [
          matchStreamProvider.overrideWithValue(stream),
          roomWaitChannelFactoryProvider.overrideWithValue(
            (_) => FakeRoomWaitChannel(),
          ),
          userStatusRepositoryProvider.overrideWithValue(statuses),
        ],
      );
      addTearDown(container.dispose);

      // provider를 세우기 **전에** 상태를 읽어 둔다 — 실제 진입 순서다.
      await container.read(userStatusProvider.notifier).refresh();
      container.read(matchRoomProvider);
      await Future<void>.delayed(Duration.zero);

      expect(stream.connects, 1);
    });

    test('⚠️ 매칭 대기면 붙는다', () async {
      // 안 붙으면 확정 통지를 못 받아 출발 시각을 지나친다.
      final app = build();
      app.statuses.status = UserStatusWaiting(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );

      await app.container.read(userStatusProvider.notifier).refresh();
      // 붙는 판정은 한 틱 미뤄진다(`build()` 중 state 변경을 피한다).
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.connects, 1);
    });

    test('매칭 확정도 붙는다', () async {
      final app = build();
      app.statuses.status = UserStatusReady(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );

      await app.container.read(userStatusProvider.notifier).refresh();
      // 붙는 판정은 한 틱 미뤄진다(`build()` 중 state 변경을 피한다).
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.connects, 1);
    });

    test('⚠️ 솔로 준비 중에는 붙지 않는다', () async {
      // 솔로는 SSE를 쓰지 않는다. 맞출 상대가 없어 모집 단계가 없다.
      final app = build();
      app.statuses.status = UserStatusReady(
        runningRoomId: 125,
        type: RoomType.solo,
        scheduledStartAt: startAt,
      );

      await app.container.read(userStatusProvider.notifier).refresh();
      // 붙는 판정은 한 틱 미뤄진다(`build()` 중 state 변경을 피한다).
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.connects, 0);
    });

    test('러닝 중에는 붙지 않는다', () async {
      // 그 구간은 WebSocket이 맡는다.
      final app = build();
      app.statuses.status = UserStatusRunning(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );

      await app.container.read(userStatusProvider.notifier).refresh();
      // 붙는 판정은 한 틱 미뤄진다(`build()` 중 state 변경을 피한다).
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.connects, 0);
    });

    test('두 번 붙지 않는다', () async {
      // 포그라운드 복귀마다 상태를 다시 읽는다. 그때마다 새로 붙으면 안 된다.
      final app = build();
      app.statuses.status = UserStatusWaiting(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );

      await app.container.read(userStatusProvider.notifier).refresh();
      await app.container.read(userStatusProvider.notifier).refresh();
      // 붙는 판정은 한 틱 미뤄진다(`build()` 중 state 변경을 피한다).
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.connects, 1);
    });

    test('⚠️ 상태를 못 읽어도 살아 있는 연결을 버리지 않는다', () async {
      // 조회 한 번 실패했다고 끊으면 그사이의 확정 통지를 놓친다.
      final app = build();
      app.statuses.status = UserStatusWaiting(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );
      await app.container.read(userStatusProvider.notifier).refresh();

      app.statuses.failure = UserStatusFailure.network;
      await app.container.read(userStatusProvider.notifier).refresh();
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.closes, 0);
    });

    test('쉬는 중이 되면 끊는다', () async {
      final app = build();
      app.statuses.status = UserStatusWaiting(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );
      await app.container.read(userStatusProvider.notifier).refresh();

      app.statuses.status = const UserStatusIdle();
      await app.container.read(userStatusProvider.notifier).refresh();
      // 끊기는 것은 비동기다. 기다리지 않으면 아직 0이다.
      await Future<void>.delayed(Duration.zero);

      expect(app.stream.closes, greaterThanOrEqualTo(1));
      expect(app.container.read(matchRoomProvider).room, isNull);
    });
  });

  group('나가기', () {
    // 누를 수 있는 곳이 둘이다 — 모집 중에는 홈 히어로, 확정 뒤에는 로비.
    // 순서가 한 곳에 있어야 한쪽만 고쳐지는 일이 없다.
    ({
      ProviderContainer container,
      FakeMatchStream stream,
      FakeMatchRepository matches,
      List<FakeRoomWaitChannel> waits,
    })
    buildWithRepo({MatchFailure? cancelFailure}) {
      final stream = FakeMatchStream();
      final matches = FakeMatchRepository(cancelFailure: cancelFailure);
      final waits = <FakeRoomWaitChannel>[];
      final container = ProviderContainer(
        overrides: [
          matchStreamProvider.overrideWithValue(stream),
          roomWaitChannelFactoryProvider.overrideWithValue(
            (_) => FakeRoomWaitChannel.into(waits),
          ),
          matchRepositoryProvider.overrideWithValue(matches),
          // 나가기가 남겨 둔 방 번호를 지운다. 진짜는 플랫폼 채널을 탄다.
          matchRoomStoreProvider.overrideWithValue(InMemoryMatchRoomStore()),
          userStatusRepositoryProvider.overrideWithValue(
            FakeUserStatusRepository(),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(matchRoomProvider);
      return (
        container: container,
        stream: stream,
        matches: matches,
        waits: waits,
      );
    }

    test('취소를 보내고 스트림을 닫고 방을 비운다', () async {
      final app = buildWithRepo();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isTrue);
      expect(app.matches.cancelCalls, 1);
      expect(app.stream.closes, greaterThanOrEqualTo(1));
      expect(app.container.read(matchRoomProvider).room, isNull);
    });

    test('⚠️ 취소할 것이 없다는 답은 실패가 아니다', () async {
      // 다른 기기에서 먼저 나갔거나 서버가 방을 닫은 뒤다 — 이미 원하던 상태다.
      final app = buildWithRepo(cancelFailure: MatchFailure.nothingToCancel);

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isTrue);
      expect(app.container.read(matchRoomProvider).room, isNull);
    });

    test('⚠️ 진짜 실패하면 방을 비우지 않는다', () async {
      // 서버는 아직 이 사람을 참가자로 알고 있다. 화면에서 지우면 나간 줄 안다.
      final app = buildWithRepo(cancelFailure: MatchFailure.network);
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isFalse);
      expect(app.container.read(matchRoomProvider).room, isNotNull);
    });

    /// 확정 뒤 이탈 — 러닝 세션 서버가 맡은 방은 REST로 나갈 수 없다(5-A·5-C).
    test('확정된 방은 대기 연결의 RUNNING_LEAVE로 나간다', () async {
      final app = buildWithRepo();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isTrue);
      expect(app.matches.cancelCalls, 0);
      expect(app.waits.single.leaves, [125]);
      expect(app.waits.single.closed, isTrue);
      expect(app.container.read(matchRoomProvider).room, isNull);
    });

    test('⚠️ 누른 사이 확정됐으면(409) RUNNING_LEAVE로 다시 보낸다', () async {
      final app = buildWithRepo(cancelFailure: MatchFailure.leaveUnavailable);
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isTrue);
      expect(app.matches.cancelCalls, 1);
      // 대기 연결이 없었으니 나가기용 연결을 잠깐 열고 닫는다.
      expect(app.waits.single.leaves, [125]);
      expect(app.waits.single.closed, isTrue);
    });

    test('⚠️ 이미 뛰기 시작했으면 방을 비우지 않는다', () async {
      final app = buildWithRepo();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.waits.single.leaveOutcomes.add(
        const LeaveRejected(WsErrorCode.runningLeaveUnavailable),
      );

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isFalse);
      expect(app.container.read(matchRoomProvider).room, isNotNull);
    });

    test('⚠️ 방이 이미 닫혔으면 나간 것으로 본다', () async {
      final app = buildWithRepo();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.waits.single.leaveOutcomes.add(
        const LeaveRejected(WsErrorCode.invalidRoomState),
      );

      final left = await app.container.read(matchRoomProvider.notifier).leave();

      expect(left, isTrue);
      expect(app.container.read(matchRoomProvider).room, isNull);
    });
  });

  /// 확정 뒤 대기 — 출발 통지와 명단 변화는 러닝 WS로만 온다(5-C).
  group('확정 뒤 대기', () {
    ({
      ProviderContainer container,
      FakeMatchStream stream,
      List<FakeRoomWaitChannel> waits,
    })
    buildWaiting() {
      final stream = FakeMatchStream();
      final waits = <FakeRoomWaitChannel>[];
      final container = ProviderContainer(
        overrides: [
          matchStreamProvider.overrideWithValue(stream),
          roomWaitChannelFactoryProvider.overrideWithValue(
            (_) => FakeRoomWaitChannel.into(waits),
          ),
          userStatusRepositoryProvider.overrideWithValue(
            FakeUserStatusRepository(),
          ),
          // 1·2·4·8초를 실제로 기다릴 수 없다.
          roomWaitBackoffProvider.overrideWithValue(const [
            Duration(milliseconds: 1),
          ]),
        ],
      );
      addTearDown(container.dispose);
      container.read(matchRoomProvider);
      return (container: container, stream: stream, waits: waits);
    }

    Future<
      ({
        ProviderContainer container,
        FakeMatchStream stream,
        List<FakeRoomWaitChannel> waits,
      })
    >
    confirmed() async {
      final app = buildWaiting();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchStarted(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      return app;
    }

    test('확정되면 RUNNING_WAIT을 보낸다', () async {
      final app = await confirmed();

      expect(app.waits.single.waits, [125]);
    });

    test('모집 중에는 대기 입장하지 않는다', () async {
      final app = buildWaiting();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      expect(app.waits, isEmpty);
    });

    test('같은 방의 갱신마다 다시 열지 않는다', () async {
      final app = await confirmed();
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.waits, hasLength(1));
    });

    test('WS로 온 RUNNING_READY로 발사 시각을 잡는다', () async {
      final app = await confirmed();

      app.waits.single.events_.add(
        WaitReady(
          runningRoomId: 125,
          scheduledStartAt: startAt,
          startsInMs: 10000,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final state = app.container.read(matchRoomProvider);
      expect(state.ready?.runningRoomId, 125);
      expect(state.launchAt, isNotNull);
    });

    test('명단 변화로 나간 사람을 뺀다', () async {
      final app = await confirmed();

      app.waits.single.events_.add(
        const WaitMembers(runningRoomId: 125, userIds: ['u-0']),
      );
      await Future<void>.delayed(Duration.zero);

      final players = app.container.read(matchRoomProvider).room!.players;
      expect(players.map((it) => it.userId), ['u-0']);
    });

    test('⚠️ 늦게 온 SSE 갱신이 나간 사람을 되살리지 않는다', () async {
      // 메인 반영은 러닝 세션 서버보다 몇 초 늦다(5-C).
      final app = await confirmed();
      app.waits.single.events_.add(
        const WaitMembers(runningRoomId: 125, userIds: ['u-0']),
      );
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      final players = app.container.read(matchRoomProvider).room!.players;
      expect(players, hasLength(1));
    });

    test('⚠️ 출발하려고 닫은 방으로는 다시 열지 않는다', () async {
      // 러닝 연결이 열린 뒤 대기 입장하면 서버가 러닝 연결을 4001로 닫는다.
      final app = await confirmed();

      await app.container
          .read(matchRoomProvider.notifier)
          .releaseWaitForLaunch(125);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.waits.single.closed, isTrue);
      expect(app.waits, hasLength(1));
    });

    test('⚠️ 서버가 방을 아직 모르면 포기하지 않고 다시 보낸다', () async {
      final app = await confirmed();

      for (var i = 0; i < 6; i++) {
        app.waits.single.errors_.add(WsErrorCode.runningSessionUnavailable);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }

      // 처음 한 번 + 다시 보낸 여섯 번.
      expect(app.waits.single.waits, hasLength(7));
    });
  });

  group('이벤트를 받는다', () {
    test('갱신은 방을 다시 그린다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      expect(
        app.container.read(matchRoomProvider).room?.status,
        RoomStatus.matching,
      );
    });

    test('⚠️ 확정 연출은 MATCH_CONFIRMED만 띄운다', () async {
      // ## 2026-11-11 백엔드 변경
      //
      // 입장 스냅샷이 `MATCH_ROOM_ENTRANCE`로 갈라져 나왔다. 그 전에는 스냅샷과
      // 갱신이 같은 이름이라 **상태 전이로** 확정을 추정했는데, 이제는 서버가
      // 확정 순간을 따로 알려 준다 — 추정할 이유가 없어졌다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      // 입장 스냅샷. 아직 모집 중이니 축하할 것이 없다.
      app.stream.emit(MatchRoomEntrance(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).justMatched, isFalse);

      // 갱신으로 온 MATCHED도 아니다. 마감은 아래 이벤트가 알린다.
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).justMatched, isFalse);

      // 모집 마감 — 확정된 그 순간이다.
      app.stream.emit(MatchStarted(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).justMatched, isTrue);
    });

    test('⚠️ 확정된 방에 입장해도 축하하지 않는다', () async {
      // 연동 가이드가 못박은 것이 이것이다 — "입장 이벤트의 status가 MATCHED여도
      // 확정 연출을 실행하지 않는다."
      //
      // 들고 있는 방이 **없는 상태로** 들어오는 것이 앱을 새로 켠 경우다. 상태
      // 전이로 판정하던 때는 `null → matched`가 전이로 보여서, 확정된 방에 붙을
      // 때마다 다시 축하했다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomEntrance(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).justMatched, isFalse);

      // 재연결로 같은 것이 또 와도 마찬가지다.
      app.stream.emit(MatchRoomEntrance(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).justMatched, isFalse);
      // 방은 들고 있다 — 연출만 없다.
      expect(
        app.container.read(matchRoomProvider).room?.status,
        RoomStatus.matched,
      );
    });

    test('⚠️ 확정 이벤트가 모집 중인 방을 실어 오면 축하하지 않는다', () async {
      // 이름만 믿지 않는다. 축하할 것은 확정된 방뿐이다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchStarted(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).justMatched, isFalse);
    });

    test('연출을 띄우고 나면 내려간다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchStarted(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.container.read(matchRoomProvider.notifier).consumeMatched();

      expect(app.container.read(matchRoomProvider).justMatched, isFalse);
      // 방은 그대로 남는다 — 연출만 끝난 것이다.
      expect(app.container.read(matchRoomProvider).room, isNotNull);
    });

    test('⚠️ 초대 방의 모집 마감에는 확정 연출이 없다', () async {
      // 초대 방은 `MATCH_CONFIRMED`를 받지 않고, 마감이 `INVITE_ROOM_UPDATED`의
      // `status: MATCHED`로 온다. 전이만 보고 판정하면 **마감에 축하가 터진다** —
      // 매칭된 것이 아니라 모집이 닫힌 것뿐이다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(
        InviteRoomEntrance(inviteRoom(RoomStatus.matching), startsInMs: 600000),
      );
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).justMatched, isFalse);

      app.stream.emit(InviteRoomUpdated(inviteRoom(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).justMatched, isFalse);
      // 방은 들고 있다 — 연출만 없다.
      expect(
        app.container.read(matchRoomProvider).room?.status,
        RoomStatus.matched,
      );
    });

    test('⚠️ 초대 방은 매칭 확정으로 집계하지 않는다', () async {
      // 매칭 퍼널 지표에 초대 방이 섞이면 성사율이 거짓이 된다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(InviteRoomUpdated(inviteRoom(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.analytics.countOf('match_confirmed'), 0);
    });

    test('⚠️ 초대 방에 MATCH_CONFIRMED가 와도 축하하지 않는다', () async {
      // 서버가 보내지 않기로 했지만, 와도 초대 방에 확정 연출이 터지면 안 된다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(InviteRoomUpdated(inviteRoom(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchStarted(inviteRoom(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).justMatched, isFalse);
    });

    test('⚠️ 취소된 방은 들고 있지 않는다', () async {
      // 참가자가 모두 빠진 방이다. 남겨두면 갈 수 없는 대기실이 남는다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.cancelled)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).room, isNull);
      expect(app.stream.closes, greaterThanOrEqualTo(1));
    });

    test('⚠️ 끝난 방은 현재 방으로 삼지 않고 연결도 끊지 않는다', () async {
      // 2026-09-18: 새 방에 신청했는데 스냅샷으로 두 시간 전에 끝낸 방이 왔다.
      // 그것을 현재 방으로 저장하니 홈이 "매칭 없음"으로 보였고, 재신청은
      // 409로 막혀 빠져나갈 길이 없었다. 그때도 상태 조회는 확정을 줬다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.finished)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).room, isNull);
      // ⚠️ 끊으면 상태가 확정이라 곧바로 다시 붙고 같은 것을 또 받는다.
      expect(app.stream.closes, 0);
    });

    test('⚠️ 끝난 방이 와도 들고 있던 방을 지우지 않는다', () async {
      // 살아 있는 방을 보고 있는데 옛 방의 마지막 상태가 끼어들 수 있다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.finished)));
      await Future<void>.delayed(Duration.zero);

      expect(
        app.container.read(matchRoomProvider).room?.status,
        RoomStatus.matched,
      );
    });

    test('시작 통지를 들고 있는다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(
        RunningReady(
          runningRoomId: 125,
          scheduledStartAt: startAt,
          startsInMs: 10000,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).ready?.startsInMs, 10000);
    });

    test('⚠️ 남의 방 시작 통지는 발사 시각을 잡지 않는다', () async {
      // 2026-09-18: 서버가 남의 방 스냅샷을 보내는 것을 확인했다. 시작 통지도
      // 같은 일이 나면, `startsInMs`가 0인 통지 하나로 **받는 즉시** 출발한다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(
        RunningReady(
          runningRoomId: 999,
          scheduledStartAt: startAt,
          startsInMs: 0,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final state = app.container.read(matchRoomProvider);
      expect(state.ready, isNull);
      // 발사 시각은 여전히 방이 말하는 시작 시각이다.
      expect(state.launch?.at, startAt);
    });

    test('⚠️ 방이 바뀌면 옛 방의 발사 시각을 버린다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(
        RunningReady(
          runningRoomId: 125,
          scheduledStartAt: startAt,
          startsInMs: 10000,
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(app.container.read(matchRoomProvider).ready, isNotNull);

      // 다른 방으로 옮겨졌다.
      final moved = RoomInfo(
        runningRoomId: 126,
        status: RoomStatus.matching,
        scheduledStartAt: startAt.add(const Duration(minutes: 5)),
        players: const [],
      );
      app.stream.emit(MatchRoomUpdated(moved));
      await Future<void>.delayed(Duration.zero);

      final state = app.container.read(matchRoomProvider);
      expect(state.ready, isNull);
      expect(state.launch?.at, moved.scheduledStartAt);
    });

    test('⚠️ 끊겨도 방 정보는 남는다', () async {
      // 잠깐 끊겼다고 대기방을 비우면 사람이 홈으로 튕긴다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.stream.breakDown();
      await Future<void>.delayed(Duration.zero);

      final state = app.container.read(matchRoomProvider);
      expect(state.room, isNotNull);
      expect(state.connected, isFalse);
      expect(state.failure, MatchStreamFailure.network);
    });

    test('활성 신청이 없다고 거절당하면 그 이유가 남는다', () async {
      final app = build();
      app.stream.failure = MatchStreamFailure.noActiveMatch;

      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      expect(
        app.container.read(matchRoomProvider).failure,
        MatchStreamFailure.noActiveMatch,
      );
    });
  });

  /// 끊긴 뒤 다시 붙는 간격. **"즉시"가 반복되면 핫루프가 된다.**
  group('재연결 백오프', () {
    /// 대기 중인 상태로 붙여 둔다. 재연결은 상태 조회를 거치므로, 그쪽이
    /// `WAITING`이라고 답해야 다시 붙는다.
    Future<({ProviderContainer container, FakeMatchStream stream})>
    waiting() async {
      final app = build();
      app.statuses.status = UserStatusWaiting(
        runningRoomId: 125,
        type: RoomType.match,
        scheduledStartAt: startAt,
      );
      await app.container.read(userStatusProvider.notifier).refresh();
      await Future<void>.delayed(Duration.zero);
      return (container: app.container, stream: app.stream);
    }

    /// 서버가 닫은 것처럼 만들고, 예약된 재연결이 돌 틈을 준다.
    ///
    /// 재연결은 타이머 → 상태 조회 → 한 틱 미룬 `connect()` 순서라 마이크로
    /// 태스크 하나로는 모자란다. 간격이 0일 때만 이 안에 붙는다.
    Future<void> breakAndSettle(FakeMatchStream stream) async {
      stream.breakDown();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    test('처음 끊기면 곧바로 다시 붙는다', () async {
      // 30분 만료가 정상 경로다 — 이미 30분을 쓴 뒤라 여기서 더 기다리면
      // 그만큼 갱신이 늦어진다.
      final app = await waiting();
      expect(app.stream.connects, 1);

      app.stream.emit(MatchRoomEntrance(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      await breakAndSettle(app.stream);

      expect(app.stream.connects, 2);
    });

    test('⚠️ 서버가 곧바로 닫으면 간격이 벌어진다', () async {
      // ## 같은 계정은 스트림을 하나만 유지한다
      //
      // 다른 기기에서 붙으면 서버가 **기존 연결을 닫는다.** 두 기기가 서로를
      // 닫으며 재접속하면, 즉시 재시도는 네트워크 속도로 도는 핫루프가 된다 —
      // 한 바퀴마다 상태 조회와 스트림 열기가 양쪽에서 나간다.
      //
      // 붙자마자 닫힌 연결을 "살아 있었다"로 세지 않아야 간격이 벌어진다.
      final app = await waiting();

      // 1회차: 붙고, 입장 이벤트를 받고, 곧바로 닫힌다 → 즉시 재연결.
      app.stream.emit(MatchRoomEntrance(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      await breakAndSettle(app.stream);
      expect(app.stream.connects, 2);

      // 2회차: 같은 일이 반복된다. 이번에는 **기다려야 한다.**
      app.stream.emit(MatchRoomEntrance(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      await breakAndSettle(app.stream);

      // 간격이 0이면 여기서 3이 된다. 입장 이벤트를 받았다는 것만으로
      // 간격을 되돌리면 두 기기가 영원히 서로를 닫는다.
      expect(app.stream.connects, 2);
    });
  });

  /// 스냅샷이 없을 때 상태 조회만으로 세우는 대타 방.
  group('RoomInfo.fromStatus', () {
    final startAt = DateTime(2026, 9, 18, 19);

    test('확정된 매칭은 확정 방이 된다', () {
      final room = RoomInfo.fromStatus(
        UserStatusReady(
          runningRoomId: 7,
          type: RoomType.match,
          scheduledStartAt: startAt,
        ),
      );

      expect(room?.status, RoomStatus.matched);
      expect(room?.runningRoomId, 7);
      // ⚠️ 인원은 스냅샷에만 있다. 0명이라고 적으면 거짓이다.
      expect(room?.players, isEmpty);
    });

    test('⚠️ 이미 달리는 중이면 시작된 방이 된다', () {
      // 여기가 `null`이면 홈이 기본 히어로로 떨어져, 달리는 중에 화면이
      // "지금 매칭하기"가 되고 들어갈 문이 없어진다.
      final room = RoomInfo.fromStatus(
        UserStatusRunning(
          runningRoomId: 7,
          type: RoomType.match,
          scheduledStartAt: startAt,
        ),
      );

      expect(room?.status, RoomStatus.started);
      expect(room?.runningRoomId, 7);
    });

    test('⚠️ 확정된 초대 방도 세운다', () {
      // 여기가 `null`이면 홈이 `HomeIdle`을 그려 **초대 방에 들어가 있는
      // 사람에게 "매칭 시작" 버튼**이 뜬다. 눌러도 409다.
      final room = RoomInfo.fromStatus(
        UserStatusReady(
          runningRoomId: 31,
          type: RoomType.invite,
          scheduledStartAt: startAt,
          targetDistanceMeters: 7000,
        ),
      );

      expect(room?.status, RoomStatus.matched);
      expect(room?.runningRoomId, 31);
      expect(room?.targetDistanceMeters, 7000);
      // ⚠️ **종류를 들고 가야 한다.** 빼면 홈이 `매칭 완료`라고 말한다.
      expect(room?.type, RoomType.invite);
    });

    test('달리는 중인 초대 방도 세운다', () {
      final room = RoomInfo.fromStatus(
        UserStatusRunning(
          runningRoomId: 31,
          type: RoomType.invite,
          scheduledStartAt: startAt,
        ),
      );

      expect(room?.status, RoomStatus.started);
      expect(room?.type, RoomType.invite);
    });

    test('매칭 방도 종류를 들고 간다', () {
      final room = RoomInfo.fromStatus(
        UserStatusReady(
          runningRoomId: 7,
          type: RoomType.match,
          scheduledStartAt: startAt,
        ),
      );

      expect(room?.type, RoomType.match);
    });

    test('솔로는 매칭 방을 세우지 않는다', () {
      // 솔로는 매칭이 아니다. 매칭 히어로를 띄우면 거짓이다.
      expect(
        RoomInfo.fromStatus(
          UserStatusRunning(
            runningRoomId: 7,
            type: RoomType.solo,
            scheduledStartAt: startAt,
          ),
        ),
        isNull,
      );
      expect(
        RoomInfo.fromStatus(
          UserStatusReady(
            runningRoomId: 7,
            type: RoomType.solo,
            scheduledStartAt: startAt,
          ),
        ),
        isNull,
      );
    });

    test('쉬는 중이거나 모르면 방이 없다', () {
      expect(RoomInfo.fromStatus(const UserStatusIdle()), isNull);
      expect(RoomInfo.fromStatus(null), isNull);
    });
  });

  group('match_confirmed', () {
    // ⚠️ **이 이벤트가 funnel 의 빠진 칸을 메운다.**
    //
    // `match_apply` 다음이 바로 `run_start` 면, 신청하고 못 뛴 사람이
    // **사람이 안 모여 성사가 안 된 것**인지 **성사됐는데 안 나타난 것**인지
    // 가를 수 없다. 둘은 고칠 곳이 완전히 다르다.
    test('모집 중에서 확정으로 넘어갈 때 한 번 남는다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchStarted(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);
      expect(app.analytics.countOf('match_confirmed'), 0);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.analytics.countOf('match_confirmed'), 1);
    });

    test('⚠️ 확정 뒤 같은 방 통지가 또 와도 한 번이다', () async {
      // 확정된 방은 스냅샷·갱신 통지를 계속 받는다. 올 때마다 남기면
      // **한 번의 성사가 여러 번으로 세어진다.**
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched, players: 3)));
      await Future<void>.delayed(Duration.zero);
      app.stream.emit(MatchStarted(room(RoomStatus.matched)));
      await Future<void>.delayed(Duration.zero);

      expect(app.analytics.countOf('match_confirmed'), 1);
    });

    test('⚠️ 혼자 남은 방은 확정이 아니라 실패로 남는다', () async {
      // 서버는 상대를 못 찾은 방도 1인으로 확정한다. 확정으로 세면 성사율이
      // 부풀려진다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched, players: 1)));
      await Future<void>.delayed(Duration.zero);

      expect(app.analytics.countOf('match_failed'), 1);
      expect(app.analytics.countOf('match_confirmed'), 0);
    });

    test('⚠️ 명단이 비면 기다렸다가 명단이 오면 센다', () async {
      // 빈 명단은 "혼자"가 아니라 "모른다"다. 그때 세면 멀쩡한 방이 실패가 된다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched, players: 0)));
      await Future<void>.delayed(Duration.zero);
      expect(app.analytics.countOf('match_failed'), 0);
      expect(app.analytics.countOf('match_confirmed'), 0);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matched, players: 3)));
      await Future<void>.delayed(Duration.zero);
      expect(app.analytics.countOf('match_confirmed'), 1);
      expect(app.analytics.countOf('match_failed'), 0);
    });
  });

  group('match_cancel 의 cancel_stage', () {
    // 확정 전 이탈을 **대기 중 취소 / 확정 후 취소 / 혼자 남은 방 이탈**로
    // 가른다. 셋은 고칠 곳이 다르다.
    Future<String?> stageAfterLeaving(RoomInfo? current) async {
      final stream = FakeMatchStream();
      final analytics = FakeAnalytics();
      final container = ProviderContainer(
        overrides: [
          analyticsProvider.overrideWithValue(analytics),
          matchStreamProvider.overrideWithValue(stream),
          roomWaitChannelFactoryProvider.overrideWithValue(
            (_) => FakeRoomWaitChannel(),
          ),
          matchRepositoryProvider.overrideWithValue(FakeMatchRepository()),
          matchRoomStoreProvider.overrideWithValue(InMemoryMatchRoomStore()),
          userStatusRepositoryProvider.overrideWithValue(
            FakeUserStatusRepository(),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.read(matchRoomProvider);
      if (current != null) {
        container.read(matchRoomProvider.notifier).connect();
        await Future<void>.delayed(Duration.zero);
        stream.emit(MatchRoomUpdated(current));
        await Future<void>.delayed(Duration.zero);
      }

      await container.read(matchRoomProvider.notifier).leave();
      return analytics.paramsOf('match_cancel')?['cancel_stage'] as String?;
    }

    test('모집 중이면 waiting', () async {
      expect(await stageAfterLeaving(room(RoomStatus.matching)), 'waiting');
    });

    test('함께 뛸 사람이 정해졌으면 confirmed', () async {
      expect(await stageAfterLeaving(room(RoomStatus.matched)), 'confirmed');
    });

    test('혼자 남은 방이면 alone', () async {
      expect(
        await stageAfterLeaving(room(RoomStatus.matched, players: 1)),
        'alone',
      );
    });

    test('방을 모르면 unknown', () async {
      expect(await stageAfterLeaving(null), 'unknown');
    });
  });

  /// ⚠️ **기기 시계를 믿지 않는다.**
  ///
  /// 시계가 20시간 뒤처진 기기에서 `모집 마감까지 23:58:26`이 떴다(실측
  /// 2026-10-29). 사용자 설정이나 시간대 오류로 실제 기기에서도 생긴다.
  group('서버 시계로 남은 시간을 센다', () {
    test('입장 이벤트의 startsInMs로 보정을 배운다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      // 서버는 "시작까지 10분"이라고 말한다. 기기 시계로 재면 시작까지
      // 1시간 10분이 남은 것처럼 보인다 — 기기가 1시간 뒤처졌다.
      final scheduled = DateTime.now().add(const Duration(minutes: 70));
      app.stream.emit(
        InviteRoomEntrance(
          RoomInfo(
            runningRoomId: 130,
            type: RoomType.invite,
            status: RoomStatus.matching,
            scheduledStartAt: scheduled,
            players: const [],
          ),
          startsInMs: const Duration(minutes: 10).inMilliseconds,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final offset = app.container.read(matchRoomProvider).serverOffset;
      // 서버가 60분 앞서 있다.
      expect(offset.inMinutes, closeTo(60, 1));
    });

    test('⚠️ 보정이 남은 시간에 실제로 반영된다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      final deviceNow = DateTime.now();
      final scheduled = deviceNow.add(const Duration(minutes: 70));
      app.stream.emit(
        InviteRoomEntrance(
          RoomInfo(
            runningRoomId: 130,
            type: RoomType.invite,
            status: RoomStatus.matching,
            scheduledStartAt: scheduled,
            // 마감은 시작 1분 전이다.
            closeAt: scheduled.subtract(const Duration(minutes: 1)),
            players: const [],
          ),
          startsInMs: const Duration(minutes: 10).inMilliseconds,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      final state = app.container.read(matchRoomProvider);
      final left = state.room!.closeAt!.difference(state.serverNow(deviceNow));
      // 서버 기준으로는 마감까지 9분이다. 기기 시계로 재면 69분이 된다.
      expect(left.inMinutes, closeTo(9, 1));
    });

    test('startsInMs가 없으면 보정하지 않는다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(InviteRoomEntrance(inviteRoom(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).serverOffset, Duration.zero);
    });

    test('⚠️ 매칭 방은 보정을 받을 길이 없다', () async {
      // `MATCH_ROOM_UPDATED`에 기준 시각이 없다. 지금까지와 같이 0으로 둔다 —
      // 고치려면 서버가 스냅샷에 실어 줘야 한다.
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      app.stream.emit(MatchRoomUpdated(room(RoomStatus.matching)));
      await Future<void>.delayed(Duration.zero);

      expect(app.container.read(matchRoomProvider).serverOffset, Duration.zero);
    });

    test('기기 시계가 맞으면 보정이 0에 가깝다', () async {
      final app = build();
      app.container.read(matchRoomProvider.notifier).connect();
      await Future<void>.delayed(Duration.zero);

      final scheduled = DateTime.now().add(const Duration(minutes: 10));
      app.stream.emit(
        InviteRoomEntrance(
          RoomInfo(
            runningRoomId: 130,
            type: RoomType.invite,
            status: RoomStatus.matching,
            scheduledStartAt: scheduled,
            players: const [],
          ),
          startsInMs: const Duration(minutes: 10).inMilliseconds,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(
        app.container.read(matchRoomProvider).serverOffset.inSeconds.abs(),
        lessThan(2),
      );
    });
  });
}
