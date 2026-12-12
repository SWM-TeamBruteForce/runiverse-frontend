import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runiverse/app/app.dart';
import 'package:runiverse/app/router/app_routes.dart';
import 'package:runiverse/core/strings/app_strings.dart';
import 'package:runiverse/core/widgets/v2/party_chip.dart';
import 'package:runiverse/features/app_update/data/fake_app_version_repository.dart';
import 'package:runiverse/features/app_update/presentation/app_version_provider.dart';
import 'package:runiverse/features/chat/data/fake_chat_repository.dart';
import 'package:runiverse/features/chat/presentation/chat_provider.dart';
import 'package:runiverse/features/matching/data/fake_match_repository.dart';
import 'package:runiverse/features/matching/data/fake_match_stream.dart';
import 'package:runiverse/features/matching/domain/match_event.dart';
import 'package:runiverse/features/matching/domain/room_info.dart';
import 'package:runiverse/features/matching/domain/room_invitation.dart';
import 'package:runiverse/features/matching/presentation/match_register_provider.dart';
import 'package:runiverse/features/matching/presentation/match_room_page.dart';
import 'package:runiverse/features/matching/presentation/match_room_provider.dart';
import 'package:runiverse/features/notification/data/fake_app_stream.dart';
import 'package:runiverse/features/notification/data/fake_notification_repository.dart';
import 'package:runiverse/features/notification/presentation/notification_provider.dart';
import 'package:runiverse/features/session/data/fake_user_status_repository.dart';
import 'package:runiverse/features/session/domain/user_status.dart';
import 'package:runiverse/features/session/presentation/user_status_provider.dart';
import 'package:runiverse/features/session/presentation/running_connection_provider.dart';

import 'fake_room_wait_channel.dart';

/// 대기방 (S10) — **무엇을 보여주고, 나갈 때 무엇을 알리는가.**
///
/// 확정 뒤에 나가면 20분 동안 다시 신청할 수 없다. 그 사실을 나간 뒤에 알리면
/// 속았다고 느낀다 — 언제 겁을 주고 언제 주지 않는가가 여기의 핵심이다.
void main() {
  final startAt = DateTime.now().add(const Duration(minutes: 30));
  final closeAtSoon = DateTime.now().add(const Duration(minutes: 20));
  final closedAlready = DateTime.now().subtract(const Duration(minutes: 5));

  RoomInfo room({
    required RoomStatus status,
    DateTime? closeAt,
    int players = 3,
    bool deletedLast = false,
    List<String>? names,
  }) => RoomInfo(
    runningRoomId: 125,
    status: status,
    scheduledStartAt: startAt,
    closeAt: closeAt,
    targetDistanceMeters: 5000,
    players: [
      for (var i = 0; i < players; i++)
        RoomPlayer(
          userId: 'u-$i',
          nickname: names?[i] ?? '러너$i',
          isDeleted: deletedLast && i == players - 1,
        ),
    ],
  );

  /// 같은 모양의 초대 방. `type`과 `invitations`만 다르다.
  RoomInfo inviteRoom({
    required RoomStatus status,
    DateTime? closeAt,
    int players = 2,
    List<String> invited = const [],
  }) => RoomInfo(
    runningRoomId: 130,
    type: RoomType.invite,
    status: status,
    scheduledStartAt: startAt,
    closeAt: closeAt,
    targetDistanceMeters: 5000,
    players: [
      for (var i = 0; i < players; i++)
        RoomPlayer(userId: 'u-$i', nickname: '러너$i', isDeleted: false),
    ],
    invitations: [
      for (final nickname in invited)
        RoomInvitation(
          userId: 'i-$nickname',
          nickname: nickname,
          isDeleted: false,
        ),
    ],
  );

  /// 대기방을 띄우고 첫 스냅샷을 밀어 넣는다.
  ///
  /// ⚠️ `pumpAndSettle`을 쓰지 못한다. 카운트다운이 1초 타이머를 계속 돌려
  /// 화면이 영영 잠잠해지지 않는다.
  Future<
    ({
      FakeMatchStream stream,
      FakeMatchRepository matches,
      List<FakeRoomWaitChannel> waits,
    })
  >
  pumpRoom(WidgetTester tester, {required RoomInfo snapshot}) async {
    final stream = FakeMatchStream();
    final matches = FakeMatchRepository();
    final waits = <FakeRoomWaitChannel>[];

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          // 스플래시가 **토큰 복원보다 먼저** 앱 버전을 확인한다. 진짜를 두면
          // dio가 서버 주소를 찾다 죽고, 판정을 못 받은 화면은 넘어가지 않는다.
          appVersionRepositoryProvider.overrideWithValue(
            FakeAppVersionRepository(),
          ),
          matchStreamProvider.overrideWithValue(stream),
          roomWaitChannelFactoryProvider.overrideWithValue(
            (_) => FakeRoomWaitChannel.into(waits),
          ),
          // 채팅 버튼이 보이는 순간 chatProvider가 서고, 그것이 진짜 저장소를
          // 세운다 — 서버 주소가 없는 테스트에서는 거기서 죽는다.
          chatRepositoryProvider.overrideWithValue(FakeChatRepository()),
          matchRepositoryProvider.overrideWithValue(matches),
          userStatusRepositoryProvider.overrideWithValue(
            // ⚠️ 대기로 답하게 둔다. 끊긴 뒤 재연결이 이 값을 실제로 읽는데,
            // `IDLE`이면 "신청한 적 없다"로 읽혀 방을 비우는 것이 맞는 동작이
            // 된다 — 대기방을 띄워놓고 상태만 idle인 상황은 서버에 없다.
            FakeUserStatusRepository(
              status: UserStatusWaiting(
                runningRoomId: 1,
                type: RoomType.match,
                scheduledStartAt: startAt,
              ),
            ),
          ),
          // 홈으로 나가면 셸이 앱 스트림을 만들고,
          // 로그인돼 있으면 첫 페이지도 받는다. 진짜를 두면 dio가 서버 주소를
          // 찾다 죽는다.
          appStreamProvider.overrideWithValue(FakeAppStream()),
          notificationRepositoryProvider.overrideWithValue(
            FakeNotificationRepository(),
          ),
        ],
        child: const RuniverseApp(initialLocation: AppRoutes.matchRoom),
      ),
    );
    await tester.pump();

    // 화면이 소유하지 않으므로 provider를 직접 붙인다 — 실제로는 유저 상태가
    // 대기·확정일 때 앱이 붙여 둔 상태로 들어온다.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(MatchRoomPage)),
    );
    container.read(matchRoomProvider.notifier).connect();
    await tester.pump();
    stream.emit(MatchRoomUpdated(snapshot));
    await tester.pump();
    await tester.pump();

    return (stream: stream, matches: matches, waits: waits);
  }

  Future<void> tick(WidgetTester tester) async {
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// 목록 아래쪽을 끌어온다.
  ///
  /// 테스트 화면이 800×600이라 나가기 안내가 화면 밖으로 밀린다. 실제 기기에서
  /// 보이지 않는다는 뜻은 아니다 — 스크롤하면 나온다.
  Future<void> revealBottom(WidgetTester tester) async {
    await tester.drag(find.byType(ListView), const Offset(0, -400));
    await tick(tester);
  }

  group('무엇을 보여주는가', () {
    testWidgets('첫 스냅샷이 오기 전에는 기다리는 중임을 보여준다', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            // 스플래시가 **토큰 복원보다 먼저** 앱 버전을 확인한다. 진짜를 두면
            // dio가 서버 주소를 찾다 죽고, 판정을 못 받은 화면은 넘어가지 않는다.
            appVersionRepositoryProvider.overrideWithValue(
              FakeAppVersionRepository(),
            ),
            matchStreamProvider.overrideWithValue(FakeMatchStream()),
            roomWaitChannelFactoryProvider.overrideWithValue(
              (_) => FakeRoomWaitChannel(),
            ),
            chatRepositoryProvider.overrideWithValue(FakeChatRepository()),
            matchRepositoryProvider.overrideWithValue(FakeMatchRepository()),
            userStatusRepositoryProvider.overrideWithValue(
              FakeUserStatusRepository(),
            ),
          ],
          child: const RuniverseApp(initialLocation: AppRoutes.matchRoom),
        ),
      );
      await tester.pump();

      // 빈 화면은 고장으로 읽힌다.
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    });

    testWidgets('⚠️ 단계에 따라 화면 이름이 갈린다', (tester) async {
      // 같은 화면이 두 단계를 맡는다. **제목이 그 단계를 알리는 유일한
      // 자리다** — 상태를 따로 적는 줄이 없다.
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closeAtSoon),
      );

      expect(find.text(AppStrings.matchRoomWaiting), findsOneWidget);
      expect(find.text(AppStrings.matchRoomMatched), findsNothing);
    });

    testWidgets('확정되면 제목이 매칭 완료로 바뀐다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );

      expect(find.text(AppStrings.matchRoomMatched), findsOneWidget);
    });

    testWidgets('모집 중에는 마감까지 세고 인원을 알린다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closeAtSoon),
      );

      expect(find.text(AppStrings.matchRoomWaiting), findsOneWidget);
      expect(find.text(AppStrings.matchRoomCloseLabel), findsOneWidget);
      expect(find.text(AppStrings.matchRoomJoined(3)), findsOneWidget);
    });

    testWidgets('확정 뒤에는 출발까지 센다', (tester) async {
      // 모집 중과 확정 뒤에 사람이 기다리는 것이 다르다.
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );

      expect(find.text(AppStrings.matchRoomMatched), findsOneWidget);
      expect(find.text(AppStrings.matchRoomStartLabel), findsOneWidget);
    });

    testWidgets('세션 정보와 파티원을 보여준다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );

      expect(find.text(AppStrings.matchSlotTime(startAt)), findsOneWidget);
      expect(find.text(AppStrings.matchDistanceText(5)), findsOneWidget);
      expect(find.text(AppStrings.matchRoomPlayers(3)), findsOneWidget);
      expect(find.text('러너0'), findsOneWidget);
    });

    testWidgets('⚠️ 이름 길이가 달라도 아바타 간격이 고르다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: room(
          status: RoomStatus.matched,
          closeAt: closedAlready,
          players: 4,
          names: const ['나', '김도윤', '열여섯자까지되는긴닉네임이야', '이서연'],
        ),
      );

      double avatarX(int index) => tester
          .getCenter(
            find.descendant(
              of: find.byType(PartyChip).at(index),
              matching: find.byType(Container),
            ),
          )
          .dx;

      // 칩 폭을 이름 길이에 맡기면 여기서 어긋난다.
      final step = avatarX(1) - avatarX(0);
      expect(avatarX(2) - avatarX(1), moreOrLessEquals(step, epsilon: 0.01));
      expect(avatarX(3) - avatarX(2), moreOrLessEquals(step, epsilon: 0.01));
    });

    testWidgets('⚠️ 탈퇴한 참가자도 자리를 지킨다', (tester) async {
      // 빼면 인원 수가 방과 어긋난다.
      await pumpRoom(
        tester,
        snapshot: room(
          status: RoomStatus.matched,
          closeAt: closedAlready,
          deletedLast: true,
        ),
      );

      expect(find.text(AppStrings.matchRoomPlayers(3)), findsOneWidget);
      expect(find.text(AppStrings.matchRoomDeletedPlayer), findsOneWidget);
    });

    testWidgets('⚠️ 끊기면 무엇이 멈췄는지 알린다', (tester) async {
      // 방은 그대로 두되, 인원이 바뀌어도 안 보인다는 사실은 말해야 한다.
      final app = await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closeAtSoon),
      );

      app.stream.breakDown();
      // ⚠️ 두 번 민다. 첫 프레임에 오류가 전달되고, 그것이 바꾼 상태는 다음
      // 프레임에야 화면에 닿는다. 1초짜리 재연결 예약보다는 이르다.
      await tester.pump();
      await tester.pump();

      expect(find.text(AppStrings.matchRoomDisconnected), findsOneWidget);
      // 방은 남아 있다 — 잠깐 끊겼다고 사람을 홈으로 튕기지 않는다.
      expect(find.text(AppStrings.matchRoomPlayers(3)), findsOneWidget);
    });

    testWidgets('⚠️ 다시 붙으면 경고를 내린다', (tester) async {
      // 서버는 30분마다 스트림을 정상으로 닫는다. 끊긴 채로 두면 확정 통지를
      // 놓치므로 스스로 다시 붙고, 붙었으면 겁주던 문구를 거둬야 한다.
      final app = await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closeAtSoon),
      );

      app.stream.breakDown();
      await tester.pump();
      await tester.pump();
      expect(find.text(AppStrings.matchRoomDisconnected), findsOneWidget);

      // 재연결 예약이 깨어날 만큼 흘린다.
      await tester.pump(const Duration(seconds: 2));
      await tick(tester);

      expect(find.text(AppStrings.matchRoomDisconnected), findsNothing);
      expect(find.text(AppStrings.matchRoomPlayers(3)), findsOneWidget);
      // 새로 붙었다 — 닫고 다시 여는 것이 한 번씩 일어났다.
      expect(app.stream.connects, 2);
    });
  });

  group('나가기', () {
    testWidgets('모집 중에는 겁주지 않고, 기다리지 않아도 된다고 말한다', (tester) async {
      // 마감 전에 나가는 것은 제재 대상이 아니다. 그래도 화면에서 "나가도
      // 된다"고 하지 않는다 — 지켜보다 나가는 사람이 많다.
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closeAtSoon),
      );

      expect(find.text(AppStrings.matchRoomWaitingHint), findsOneWidget);
      expect(find.text(AppStrings.matchRoomLeaveFree), findsNothing);
      expect(find.text(AppStrings.matchRoomLeavePenalty), findsNothing);

      // 나가도 제재가 없다는 말은 확인 창이 한다.
      await tester.tap(find.text(AppStrings.matchRoomCancel));
      await tick(tester);

      expect(find.text(AppStrings.matchRoomLeaveFree), findsOneWidget);
    });

    testWidgets('⚠️ 마감이 지났으면 20분 제한을 미리 알린다', (tester) async {
      // 나간 뒤에 알리면 속았다고 느낀다.
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.matchRoomLeavePenalty), findsOneWidget);
    });

    testWidgets('⚠️ 마감이 지났는데 방이 아직 모집 중이어도 기다리라고 하지 않는다', (tester) async {
      // 서버가 방을 닫기 전의 틈이다. 이때 나가면 이미 제재가 걸린다.
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closedAlready),
      );

      expect(find.text(AppStrings.matchRoomLeavePenalty), findsOneWidget);
      expect(find.text(AppStrings.matchRoomWaitingHint), findsNothing);
    });

    testWidgets('⚠️ 혼자 남은 방은 마감이 지나도 면제다', (tester) async {
      // 있지도 않은 제재로 겁주지 않는다.
      await pumpRoom(
        tester,
        snapshot: room(
          status: RoomStatus.matched,
          closeAt: closedAlready,
          players: 1,
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.matchRoomLeaveFree), findsOneWidget);
    });

    testWidgets('묻지 않고 나가지 않는다', (tester) async {
      final app = await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );

      await tester.tap(find.text(AppStrings.matchRoomLeave));
      await tick(tester);

      expect(find.text(AppStrings.matchRoomLeaveTitle), findsOneWidget);
      expect(app.matches.cancelCalls, 0);
    });

    testWidgets('남아 있겠다고 하면 아무 일도 없다', (tester) async {
      final app = await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );

      await tester.tap(find.text(AppStrings.matchRoomLeave));
      await tick(tester);
      await tester.tap(find.text(AppStrings.matchRoomStay));
      await tick(tester);

      expect(app.matches.cancelCalls, 0);
      expect(find.byType(MatchRoomPage), findsOneWidget);
    });

    testWidgets('나가겠다고 하면 RUNNING_LEAVE를 보내고 스트림을 닫는다', (tester) async {
      // 확정된 방은 REST로 나갈 수 없다 — 러닝 WS로 나간다(명세 5-C).
      final app = await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matched, closeAt: closedAlready),
      );

      await tester.tap(find.text(AppStrings.matchRoomLeave));
      await tick(tester);
      await tester.tap(find.text(AppStrings.matchRoomLeaveConfirm));
      await tick(tester);

      expect(app.matches.cancelCalls, 0);
      expect(app.waits.expand((it) => it.leaves), isNotEmpty);
      // 남겨두면 지난 방의 이벤트가 계속 올라온다.
      expect(app.stream.isConnected, isFalse);
    });

    testWidgets('모집 중에는 버튼 문구가 취소다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: room(status: RoomStatus.matching, closeAt: closeAtSoon),
      );

      expect(find.text(AppStrings.matchRoomCancel), findsOneWidget);
    });
  });

  /// 초대 방 — **매칭 방과 같은 화면이 `type`으로 갈린다.**
  group('초대 방', () {
    testWidgets('⚠️ 제목이 매칭 완료가 아니다', (tester) async {
      // 매칭이 성사된 것이 아니라 더 들어올 자리가 닫힌 것뿐이다.
      await pumpRoom(tester, snapshot: inviteRoom(status: RoomStatus.matched));

      expect(find.text(AppStrings.inviteRoomClosed), findsOneWidget);
      expect(find.text(AppStrings.matchRoomMatched), findsNothing);
    });

    testWidgets('모집 중에는 러너를 모으는 중이라고 말한다', (tester) async {
      await pumpRoom(tester, snapshot: inviteRoom(status: RoomStatus.matching));

      expect(find.text(AppStrings.inviteRoomWaiting), findsOneWidget);
      expect(find.text(AppStrings.matchRoomWaiting), findsNothing);
    });

    testWidgets('⚠️ 매칭 제재 문구를 말하지 않는다', (tester) async {
      // 초대 방은 나가기 제재가 없다. 매칭 문구를 쓰면 거짓말이다.
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matched,
          closeAt: closedAlready,
        ),
      );
      expect(find.text(AppStrings.inviteRoomLeaveFree), findsNothing);

      // 나가면 어떻게 되는지는 확인 창이 말한다.
      await tester.tap(find.text(AppStrings.inviteRoomLeave));
      await tick(tester);

      expect(find.text(AppStrings.matchRoomLeavePenalty), findsNothing);
      expect(find.text(AppStrings.inviteRoomLeaveFree), findsOneWidget);
    });

    testWidgets('마지막 사람이면 나갈 때 방이 사라진다고 알린다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: inviteRoom(status: RoomStatus.matched, players: 1),
      );
      expect(find.text(AppStrings.inviteRoomLeaveLast), findsNothing);

      await tester.tap(find.text(AppStrings.inviteRoomLeave));
      await tick(tester);

      expect(find.text(AppStrings.inviteRoomLeaveLast), findsOneWidget);
    });

    testWidgets('⚠️ 러너 초대와 나가기 사이에 안내 줄을 두지 않는다', (tester) async {
      // 줄이 두 버튼 사이에 끼어 어느 버튼 얘기인지 흐려진다. 제재가 없어
      // 미리 알릴 것도 없다.
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 1,
          closeAt: closeAtSoon,
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomInviteCta), findsOneWidget);
      expect(find.text(AppStrings.inviteRoomLeaveLast), findsNothing);
      expect(find.text(AppStrings.inviteRoomAloneWarning), findsNothing);
    });

    testWidgets('둘 이상 모인 방도 안내 줄을 두지 않는다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 2,
          invited: ['민수'],
          closeAt: closeAtSoon,
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomInviteCta), findsOneWidget);
      expect(find.text(AppStrings.inviteRoomLeaveFree), findsNothing);
    });

    testWidgets('⚠️ 답을 기다리는 초대가 자리에 선다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 1,
          invited: ['민수'],
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomPending('민수')), findsOneWidget);
    });

    testWidgets('⚠️ 모집 마감으로 invitations가 비면 초대 자리가 사라진다', (tester) async {
      // 서버가 마감에 빈 배열을 보낸다 — 따로 지우지 않아도 사라져야 한다.
      final app = await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 1,
          invited: ['민수'],
        ),
      );
      await revealBottom(tester);
      expect(find.text(AppStrings.inviteRoomPending('민수')), findsOneWidget);

      app.stream.emit(
        InviteRoomUpdated(inviteRoom(status: RoomStatus.matched, players: 2)),
      );
      await tick(tester);

      expect(find.textContaining('초대 중'), findsNothing);
    });

    testWidgets('모집 중이고 자리가 남으면 초대 버튼이 선다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: inviteRoom(status: RoomStatus.matching, players: 2),
      );

      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomInviteCta), findsOneWidget);
    });

    testWidgets('⚠️ 자리가 없으면 초대 버튼이 없다', (tester) async {
      // 꽉 찬 방에도 서버는 초대를 받아 주지만 상대가 수락할 때 막힌다.
      await pumpRoom(
        tester,
        snapshot: inviteRoom(status: RoomStatus.matching, players: 4),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomInviteCta), findsNothing);
    });

    testWidgets('모집이 마감되면 초대 버튼이 없다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: inviteRoom(status: RoomStatus.matched, players: 2),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomInviteCta), findsNothing);
    });

    testWidgets('매칭 방에는 초대 버튼이 없다', (tester) async {
      await pumpRoom(tester, snapshot: room(status: RoomStatus.matching));
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomInviteCta), findsNothing);
    });

    testWidgets('⚠️ 혼자인 방은 마감 전에 혼자 달리게 된다고 알린다', (tester) async {
      // 초대 취소도 CANCELLED도 없어서, 마감 전 나가기가 유일한 출구다.
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 1,
          closeAt: DateTime.now().add(const Duration(minutes: 2)),
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomAloneWarning), findsOneWidget);
    });

    testWidgets('답을 기다리는 초대가 있으면 경고하지 않는다', (tester) async {
      // 아직 올 사람이 있다.
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 1,
          invited: ['민수'],
          closeAt: DateTime.now().add(const Duration(minutes: 2)),
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomAloneWarning), findsNothing);
    });

    testWidgets('마감이 멀면 경고하지 않는다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: inviteRoom(
          status: RoomStatus.matching,
          players: 1,
          closeAt: closeAtSoon,
        ),
      );
      await revealBottom(tester);

      expect(find.text(AppStrings.inviteRoomAloneWarning), findsNothing);
    });
  });

  /// ⚠️ **자유 거리가 칸을 비우던 자리다.**
  group('목표 거리', () {
    testWidgets('⚠️ 3/5/10km가 아닌 거리도 적는다', (tester) async {
      // `TargetDistance`를 거치면 7000은 `null`이 되어 **옆 칸이 그대로
      // 빈다**(실측 2026-10-29).
      await pumpRoom(
        tester,
        snapshot: RoomInfo(
          runningRoomId: 130,
          type: RoomType.invite,
          status: RoomStatus.matching,
          scheduledStartAt: startAt,
          targetDistanceMeters: 7000,
          players: const [
            RoomPlayer(userId: 'u-0', nickname: '러너0', isDeleted: false),
          ],
        ),
      );

      expect(find.text('7 km'), findsOneWidget);
    });

    testWidgets('하프는 소수 자리가 남는다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: RoomInfo(
          runningRoomId: 130,
          type: RoomType.invite,
          status: RoomStatus.matching,
          scheduledStartAt: startAt,
          targetDistanceMeters: 21098,
          players: const [
            RoomPlayer(userId: 'u-0', nickname: '러너0', isDeleted: false),
          ],
        ),
      );

      expect(find.text('21.098 km'), findsOneWidget);
    });

    testWidgets('매칭 방의 5km도 그대로다', (tester) async {
      await pumpRoom(tester, snapshot: room(status: RoomStatus.matching));

      expect(find.text('5 km'), findsOneWidget);
    });

    testWidgets('거리를 모르면 칸을 비운다', (tester) async {
      await pumpRoom(
        tester,
        snapshot: RoomInfo(
          runningRoomId: 130,
          type: RoomType.invite,
          status: RoomStatus.matching,
          scheduledStartAt: startAt,
          players: const [
            RoomPlayer(userId: 'u-0', nickname: '러너0', isDeleted: false),
          ],
        ),
      );

      expect(find.text(AppStrings.matchDistanceLabel), findsNothing);
    });
  });

  group('나가기 버튼', () {
    testWidgets('⚠️ 초대 방은 매칭 취소라고 하지 않는다', (tester) async {
      // 매칭을 신청한 적이 없고 제재도 없다.
      await pumpRoom(tester, snapshot: inviteRoom(status: RoomStatus.matching));

      expect(find.text(AppStrings.matchRoomCancel), findsNothing);
      expect(find.text(AppStrings.inviteRoomLeave), findsOneWidget);
    });

    testWidgets('매칭 방은 모집 중에 매칭 취소라고 한다', (tester) async {
      await pumpRoom(tester, snapshot: room(status: RoomStatus.matching));

      expect(find.text(AppStrings.matchRoomCancel), findsOneWidget);
    });
  });

  /// ⚠️ **스택 없이 이 화면에 들어올 수 있다.**
  ///
  /// 초대 등록이 `go`로 들어오던 동안 방을 나가도 `pop()`이 아무 일도 하지
  /// 않아 **빈 방 화면에 갇혔다**(실측 2026-10-29). 딥링크도 같은 모양이다.
  group('나갈 때 갇히지 않는다', () {
    testWidgets('방이 사라지면 홈으로 간다 — 돌아갈 스택이 없어도', (tester) async {
      final app = await pumpRoom(
        tester,
        snapshot: inviteRoom(status: RoomStatus.matching),
      );

      // 서버가 방을 닫았다(나가기·취소 뒤의 모습이다).
      app.stream.emit(MatchRoomUpdated(room(status: RoomStatus.cancelled)));
      await tick(tester);

      // 방 화면이 아니다 — 빈 방에 남아 있으면 로딩만 도는 화면이다.
      expect(find.byType(MatchRoomPage), findsNothing);
    });
  });
}
