import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:runiverse/app/router/app_routes.dart';
import 'package:runiverse/core/analytics/analytics.dart';
import 'package:runiverse/core/strings/app_strings.dart';
import 'package:runiverse/core/theme/v2/app_colors.dart';
import 'package:runiverse/core/theme/v2/app_radius.dart';
import 'package:runiverse/core/theme/v2/app_spacing.dart';
import 'package:runiverse/core/theme/v2/app_typography.dart';
import 'package:runiverse/core/theme/v2/run_palette.dart';
import 'package:runiverse/core/widgets/v2/app_button.dart';
import 'package:runiverse/core/widgets/v2/fact_card.dart';
import 'package:runiverse/core/widgets/v2/party_chip.dart';
import 'package:runiverse/core/widgets/v2/surface_card.dart';
import 'package:runiverse/features/auth/presentation/auth_provider.dart';
import 'package:runiverse/features/auth/presentation/auth_state.dart';
import 'package:runiverse/features/matching/domain/room_info.dart';
import 'package:runiverse/features/matching/presentation/match_room_provider.dart';
import 'package:runiverse/features/session/domain/location_repository.dart';
import 'package:runiverse/features/session/domain/party_board.dart';
import 'package:runiverse/features/session/domain/run_session_state.dart';
import 'package:runiverse/features/session/domain/user_status.dart';
import 'package:runiverse/features/session/presentation/party_provider.dart';
import 'package:runiverse/features/session/presentation/run_session_provider.dart';
import 'package:runiverse/features/session/presentation/running_connection_provider.dart';
import 'package:runiverse/features/session/presentation/watch_link_provider.dart';
import 'package:runiverse/features/session/domain/party_color.dart';

/// 출발 대기실 (S11, Figma `43:46` · `43:113`).
///
/// 30초 전에 들어와 GPS를 잡고, 3초 전부터 숫자를 세고, 시각이 되면 출발한다.
///
/// ## ⚠️ 들어오자마자 위치를 연다
///
/// 솔로는 준비 화면이 첫 신호를 기다린 뒤에야 출발 버튼을 연다. 매칭은 서버가
/// 정한 시각에 출발하므로 기다릴 수 없다 — 대신 **미리** 연다. 30초면 대개
/// 신호가 잡히고, 안 잡혔으면 첫 신호가 오는 즉시 출발한다
/// (`RunSessionController.startWhenReady`). 이것이 없으면 `start()`가
/// 준비 상태가 아니라 조용히 아무것도 하지 않아 **러닝이 시작되지 않는다.**
///
/// 취소 불가 구간이다. 뒤로가기를 막는다 — 3초 전에 빠져나가면 방은 시작했는데
/// 이 사람만 안 뛰는 상태가 되고, 서버는 그것을 조기 이탈로 본다.
///
/// ## ⚠️ 발사 시각은 서버가 정한다
///
/// `RUNNING_READY`를 **받은 순간 + `startsInMs`**가 기준이다. 정각에 신호를
/// 보내면 네트워크 지연만큼 참가자마다 출발이 어긋나서, 서버가 미리 알리고
/// 클라가 타이머로 맞춘다. 통지를 못 받았으면 방의 `scheduledStartAt`을 쓴다 —
/// SSE가 끊겼다고 출발을 포기하지는 않는다.
///
/// ## 정본에서 뺀 것
///
/// - **지도** — 표시 전용이라 GPS 칩이 같은 정보를 준다. 지도 SDK를 이 화면에
///   더 세우면 30초 동안 켤 것이 하나 늘 뿐이다
/// - **준비 완료 버튼·파티원 준비 체크** — 서버가 참가자 준비 상태를 내려주지
///   않고, 누를 것도 없다. 서버가 시각으로 시작한다
class MatchCountdownPage extends ConsumerStatefulWidget {
  const MatchCountdownPage({super.key});

  @override
  ConsumerState<MatchCountdownPage> createState() => _MatchCountdownPageState();
}

class _MatchCountdownPageState extends ConsumerState<MatchCountdownPage> {
  Timer? _ticker;
  var _now = DateTime.now();

  /// 마지막으로 햅틱을 울린 숫자. 같은 숫자에 두 번 울리지 않는다.
  int? _buzzed;

  var _launched = false;

  /// 위치를 열 때 받은 답. 거절이면 화면이 설정으로 가는 길을 연다.
  LocationAccess? _access;

  /// 설정에 다녀온 사람을 받는 자리([_recheck]).
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _recheck);
    // 3-2-1을 그리려면 초보다 촘촘해야 한다. 1초 간격이면 숫자가 한 박자씩
    // 늦게 바뀐다.
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted) return;
      setState(() => _now = DateTime.now());
      _tick();
    });
    // build 중에 provider를 건드리면 Riverpod이 막는다. 첫 프레임 뒤로 민다.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _prefetchWatchPhotos();
      _prepare();
    });
  }

  Future<void> _prepare() async {
    final access = await ref
        .read(runSessionControllerProvider.notifier)
        .prepare();
    if (mounted) setState(() => _access = access);
  }

  /// 다시 묻는 중인가. 겹쳐 부르면 플랫폼이 **"요청이 이미 진행 중"으로
  /// 거절한다**(iOS `GeolocatorErrorPermissionRequestInProgress`).
  var _rechecking = false;

  /// 앱으로 돌아왔다. **막혀 있었으면 권한을 다시 읽는다.**
  ///
  /// iOS는 한 번 거절하면 `deniedForever`라 **설정 앱에 다녀와야** 한다. 권한을
  /// [initState]에서 한 번만 읽으면, 켜고 돌아와도 "위치 권한이 없어요"가
  /// 그대로 남는다(`run_prepare_page._recheck`에 같은 설명을 적어 뒀다).
  ///
  /// ⚠️ **발사한 뒤에는 손대지 않는다.** [_launch]가 러닝 화면으로 바꿔치기한
  /// 뒤라 이 화면은 사라지는 중이고, 거기서 `prepare()`를 다시 부르면 **방금
  /// 연 위치 구독을 끊고 새로 연다.**
  ///
  /// ⚠️ **아직 묻는 중(`_access == null`)이면 손대지 않는다.** 권한 팝업이 떠
  /// 있는 동안에도 앱은 `resumed`로 돌아온다.
  Future<void> _recheck() async {
    final access = _access;
    if (_launched || access == null || access.isGranted || _rechecking) return;

    _rechecking = true;
    try {
      await _prepare();
    } finally {
      _rechecking = false;
    }
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  void _tick() {
    final launch = ref.read(matchRoomProvider).launch;
    if (launch == null) return;

    final number = launch.countdownNumber(_now);
    if (number != null && number != _buzzed) {
      // 화면을 안 보고 있어도 출발을 안다.
      HapticFeedback.mediumImpact();
      _buzzed = number;
    }

    if (launch.shouldLaunch(_now)) _launch();
  }

  void _launch() {
    if (_launched) return;
    _launched = true;
    _ticker?.cancel();
    HapticFeedback.heavyImpact();

    final room = ref.read(matchRoomProvider).room;
    if (room == null || !mounted) return;

    _logLocationBlocked(room);

    // ⚠️ **명단을 지금 넘긴다.** 러닝이 시작되면 SSE가 닫혀 이 정보를 다시
    // 받을 길이 없다 — 진행·콤보 통지는 `userId`만 싣고, 명세가 정한 출처인
    // `RUNNING_STARTED` 스냅샷은 서버가 비워 보낸다.
    //
    // ⚠️ 명단은 **방 전원**이라 나도 들어 있다. 내 `userId`를 함께 넘겨 그 줄을
    // 내 레인으로 삼는다 — 안 그러면 서버가 내 진행을 보내지 않아 0m에 멈춘
    // 내 이름이 "나" 레인 옆에 또 뜬다.
    ref
        .read(partyProvider.notifier)
        .setRoster(_membersOf(room), myUserId: _myUserId);

    // ⚠️ 연결을 기다리지 않는다. 기다리면 출발이 그만큼 늦고, 늦게 붙어도
    // 좌표는 쌓였다가 한꺼번에 올라간다.
    //
    // ⚠️ **대기 연결을 먼저 닫는다.** 러닝 연결이 `RUNNING_START`를 보낼 때
    // 대기 연결이 살아 있으면 서버가 둘 중 하나를 4001로 닫는다(명세 5-C).
    final matchRoom = ref.read(matchRoomProvider.notifier);
    final connection = ref.read(runningConnectionProvider.notifier);
    unawaited(() async {
      await matchRoom.releaseWaitForLaunch(room.runningRoomId);
      await connection.openMatched(
        room.runningRoomId,
        targetDistanceMeters: room.targetDistanceMeters,
        type: room.type,
        // 명단이 비어 있으면 상태 조회로 세운 대타 방이라 인원을 모른다.
        playerCount: room.players.isEmpty ? null : room.players.length,
      );
    }());
    // 신호가 있으면 지금, 없으면 첫 신호에 출발한다. 서버는 이미 시작했다.
    unawaited(ref.read(runSessionControllerProvider.notifier).startWhenReady());

    // `pushReplacement` — 달리는 중에 뒤로 가서 대기실이 나오면 안 된다.
    context.pushReplacement(AppRoutes.runSession);
  }

  /// 출발 순간 위치를 쓸 수 없었으면 `run_start_failed` 를 남긴다.
  ///
  /// GPS 카드([_GpsCard])와 **같은 판정**이다 — 화면이 "위치 권한이 없어요"를
  /// 띄운 상태에서 출발한 경우만 센다. 아직 묻는 중(`_access == null`)이면
  /// 막힌 것이 아니라 모르는 것이라 남기지 않는다.
  ///
  /// ⚠️ 출발은 막지 않는다. 서버는 이미 시작했다.
  void _logLocationBlocked(RoomInfo room) {
    final session = ref.read(runSessionControllerProvider);
    final access = _access;
    final blocked =
        (session is RunPreparing ? session.failure : null) ??
        (access != null && !access.isGranted ? access : null);
    if (blocked == null) return;
    unawaited(
      ref
          .read(analyticsProvider)
          .runStartFailed(
            runType: room.type == RoomType.invite ? 'invite' : 'match',
            reason: switch (blocked) {
              LocationAccess.deniedForever => 'location_denied_forever',
              LocationAccess.serviceDisabled => 'location_off',
              LocationAccess.denied ||
              LocationAccess.granted => 'location_denied',
            },
          ),
    );
  }

  /// 워치에 보낼 파티원 사진을 출발 전에 만들어 둔다. 워치는 출발하며 켜지자마자
  /// SYNC로 사진을 받아 가고, 화면이 켜진 동안에는 다시 묻지 않을 수 있다.
  void _prefetchWatchPhotos() {
    final room = ref.read(matchRoomProvider).room;
    if (room == null) return;
    ref
        .read(watchLinkProvider.notifier)
        .prefetchPhotos(_membersOf(room), myUserId: _myUserId);
  }

  /// 대기방 명단. **방 전원**이라 나도 들어 있다.
  static List<PartyMember> _membersOf(RoomInfo room) => [
    for (final player in room.players)
      PartyMember(
        userId: player.userId,
        nickname: player.nickname,
        profileImageUrl: player.profileImageUrl,
      ),
  ];

  String get _myUserId {
    final auth = ref.read(authControllerProvider);
    return auth is AuthSignedIn ? auth.userId : PartyBoard.meId;
  }

  Future<void> _openSettings() =>
      ref.read(locationRepositoryProvider).openSettings();

  @override
  Widget build(BuildContext context) {
    final colors = context.appColorsV2;
    final state = ref.watch(matchRoomProvider);
    final room = state.room;
    final launch = state.launch;
    final number = launch?.countdownNumber(_now);

    final players = room?.players ?? const <RoomPlayer>[];
    // 나를 가려낼 값. 색 규칙이 나를 늘 파랑으로 둔다(`party_color.dart`).
    final auth = ref.watch(authControllerProvider);
    final myUserId = auth is AuthSignedIn ? auth.userId : null;

    return PopScope(
      // 취소 불가 구간이다. 여기서 빠져나가면 방은 시작했는데 이 사람만
      // 안 뛰는 상태가 된다.
      canPop: false,
      child: Scaffold(
        backgroundColor: colors.bgBase,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.space4),
            child: number != null
                // 3-2-1 구간에는 숫자와 파티원만 남긴다. 다른 것을 함께 두면
                // 마지막 3초에 눈이 흩어진다.
                ? Column(
                    children: [
                      _Head(subtitle: AppStrings.matchCountdownSoon),
                      Expanded(
                        child: Center(
                          child: Text(
                            '$number',
                            style: AppTypographyV2.heading01.copyWith(
                              color: colors.primary,
                              fontFeatures: const [
                                FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                      _PartyAvatars(
                        players: players,
                        size: AppSpacing.space9,
                        myUserId: myUserId,
                      ),
                      const SizedBox(height: AppSpacing.space6),
                    ],
                  )
                : Column(
                    children: [
                      _Head(
                        subtitle: launch == null
                            ? AppStrings.matchCountdownSoon
                            : '${AppStrings.matchRoomStartLabel} '
                                  '${AppStrings.matchRoomCountdown(launch.remaining(_now))}',
                      ),
                      const SizedBox(height: AppSpacing.space4),
                      if (room != null) _SessionBar(room: room),
                      const SizedBox(height: AppSpacing.space4),
                      Expanded(
                        child: _GpsCard(
                          access: _access,
                          onOpenSettings: _openSettings,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.space4),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text(
                          AppStrings.matchCountdownParty,
                          style: AppTypographyV2.body12.copyWith(
                            color: colors.textSecondary,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.space2),
                      _PartyAvatars(
                        players: players,
                        size: AppSpacing.space9 + AppSpacing.space2,
                        myUserId: myUserId,
                        withNames: true,
                      ),
                      const SizedBox(height: AppSpacing.space5),
                      Text(
                        AppStrings.matchCountdownAuto,
                        textAlign: TextAlign.center,
                        style: AppTypographyV2.body07.copyWith(
                          color: colors.textSecondary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.space1),
                      Text(
                        AppStrings.matchCountdownHint,
                        textAlign: TextAlign.center,
                        style: AppTypographyV2.body12.copyWith(
                          color: colors.textTertiary,
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

/// 제목과, 무엇을 세고 있는지 알리는 알약 배지.
///
/// 시안(`158:3458`)은 **카운트다운을 배지 안에** 둔다. 대기방처럼 크게
/// 띄우지 않는다 — 이 화면에는 지도와 참여자가 함께 있어서 숫자가 크면
/// 눈이 흩어진다.
class _Head extends StatelessWidget {
  const _Head({required this.subtitle});

  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final colors = context.appColorsV2;

    return Column(
      children: [
        Text(
          AppStrings.matchCountdownTitle,
          style: AppTypographyV2.heading06.copyWith(color: colors.textPrimary),
        ),
        const SizedBox(height: AppSpacing.space3),
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.primaryMuted,
            borderRadius: AppRadius.full,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.space5,
              vertical: AppSpacing.space3,
            ),
            child: Text(
              subtitle,
              style: AppTypographyV2.body11.copyWith(
                color: colors.matchWaiting,
                // 1초마다 갈리는 숫자다. 자릿수가 흔들리면 글자가 춤춘다.
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 시작 시각과 목표 거리 — 시안은 카드 두 장이다(`158:3462`·`158:3466`).
class _SessionBar extends StatelessWidget {
  const _SessionBar({required this.room});

  final RoomInfo room;

  @override
  Widget build(BuildContext context) {
    final meters = room.targetDistanceMeters;

    return Row(
      children: [
        Expanded(
          child: FactCard(
            label: AppStrings.matchRoomStartTimeLabel,
            value: AppStrings.matchSlotTime(room.scheduledStartAt),
          ),
        ),
        const SizedBox(width: AppSpacing.space3),
        Expanded(
          child: FactCard(
            label: AppStrings.matchDistanceLabel,
            // ⚠️ `TargetDistance`를 거치지 않는다. 3/5/10km만 아는 enum이라
            // 초대 러닝의 자유 거리(7km·하프·풀)가 `null`이 되어 `—`로 뜬다.
            //
            // 거리를 모르면 그렇다고 적는다. 임의의 값을 넣으면 목표가
            // 달라 보인다.
            value: meters == null
                ? AppStrings.runUnavailable
                : AppStrings.distanceKm(meters),
          ),
        ),
      ],
    );
  }
}

/// 지도 자리. 표시 전용 지도 대신 GPS 상태를 크게 보여준다.
class _GpsCard extends ConsumerWidget {
  const _GpsCard({required this.access, required this.onOpenSettings});

  final LocationAccess? access;
  final Future<void> Function() onOpenSettings;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = context.appColorsV2;
    final session = ref.watch(runSessionControllerProvider);
    final hasFix = session is RunPreparing && session.hasFix;
    // ⚠️ 구독을 연 뒤에 실패하는 경우가 있다. 상태의 실패를 먼저 본다.
    final blocked =
        (session is RunPreparing ? session.failure : null) ??
        (access != null && !access!.isGranted ? access : null);

    final (label, dot) = blocked != null
        ? (AppStrings.matchCountdownGpsDenied, colors.error)
        : hasFix
        ? (AppStrings.matchCountdownGpsReady, colors.success)
        : (AppStrings.matchCountdownGpsWaiting, colors.warning);

    return SurfaceCard(
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: AppSpacing.space5,
              height: AppSpacing.space5,
              decoration: BoxDecoration(
                color: dot,
                shape: BoxShape.circle,
                boxShadow: RunPaletteV2.glow(dot),
              ),
            ),
            const SizedBox(height: AppSpacing.space4),
            Text(
              label,
              style: AppTypographyV2.body07.copyWith(color: colors.textPrimary),
            ),
            if (blocked == null && !hasFix) ...[
              const SizedBox(height: AppSpacing.space1),
              Text(
                AppStrings.runWaitingFixWhy,
                textAlign: TextAlign.center,
                style: AppTypographyV2.body12.copyWith(
                  color: colors.textTertiary,
                ),
              ),
            ],
            if (blocked != null) ...[
              const SizedBox(height: AppSpacing.space4),
              AppButtonV2(
                label: AppStrings.runPermissionOpenSettings,
                variant: AppButtonV2Variant.secondary,
                expand: false,
                onPressed: onOpenSettings,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 파티원 아바타. 색 규칙은 `party_color.dart` 하나에 있다 — 러닝 중 화면과
/// 결과 화면이 같은 것을 쓴다. **나는 늘 파랑이다.**
class _PartyAvatars extends StatelessWidget {
  const _PartyAvatars({
    required this.players,
    required this.size,
    required this.myUserId,
    this.withNames = false,
  });

  final List<RoomPlayer> players;
  final double size;

  /// 나를 가려낼 값. 없으면 아무도 파랑을 받지 못한다.
  final String? myUserId;

  final bool withNames;

  @override
  Widget build(BuildContext context) {
    return PartyChipRow(
      // 이름을 보이는 자리만 칸을 넓힌다. 3-2-1 구간은 이름이 없어 칩 폭이
      // 곧 아바타 폭이고, 칸을 넓히면 아바타만 멀어진다.
      maxChipWidth: withNames ? AppSpacing.space10 : size,
      children: [
        for (var i = 0; i < players.length; i++)
          PartyChip(
            name: players[i].nickname,
            imageUrl: players[i].profileImageUrl,
            // ⚠️ **그리는 순서가 아니라 공용 규칙을 쓴다.** 시안은 이 링을
            // 준비 상태에 쓰지만 우리는 그 값을 받지 못해, 누가 누구인지
            // 구분하는 뜻으로 옮겼다. 순서대로 주면 세 화면에서 내 색이
            // 저마다 달라진다.
            accent: RunPaletteV2.lane(
              partyColorSlot(
                userId: players[i].userId,
                myUserId: myUserId,
                order: [for (final player in players) player.userId],
              ),
            ),
            size: size,
            showName: withNames,
          ),
      ],
    );
  }
}
