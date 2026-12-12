import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:runiverse/features/record/domain/run_detail.dart';
import 'package:runiverse/features/record/domain/run_record_repository.dart';
import 'package:runiverse/features/record/presentation/record_provider.dart';

/// 끝낸 직후의 결과 조회 — 내 결과가 메인으로 넘어오기를 기다린다.
///
/// 러닝은 러닝 세션 서버가 끝내고 결과는 몇 초 뒤 메인에 닿는다. 그 사이
/// 물으면 내 줄이 `RUNNING`이라 요약이 앱 값으로 떨어진다.
void main() {
  RunDetail detail({required bool running}) => RunDetail(
    runningRoomId: 7,
    distanceMeters: 5000,
    duration: const Duration(minutes: 30),
    rawSplits: const [],
    players: [
      RunPlayerResult(
        userId: 'me',
        nickname: '나',
        isMe: true,
        isRunning: running,
        duration: running ? null : const Duration(minutes: 30),
      ),
    ],
  );

  ProviderContainer containerWith(_ScriptedRepository repository) {
    final container = ProviderContainer.test(
      overrides: [
        runRecordRepositoryProvider.overrideWithValue(repository),
        runDetailSettleWaitsProvider.overrideWithValue(
          List.filled(3, const Duration(milliseconds: 1)),
        ),
      ],
    );
    // 화면이 지켜보는 것과 같게 둔다. 아무도 안 보면 auto-dispose라 기다리는
    // 사이 버려진다.
    container.listen(runDetailProvider(7), (_, _) {});
    return container;
  }

  test('내 결과가 아직 달리는 중이면 넘어올 때까지 다시 받는다', () async {
    final repository = _ScriptedRepository([
      detail(running: true),
      detail(running: true),
      detail(running: false),
    ]);
    final container = containerWith(repository);

    final result = await container.read(runDetailProvider(7).future);

    expect(repository.calls, 3);
    expect(result.players.single.hasRecord, isTrue);
  });

  test('이미 넘어왔으면 한 번만 받는다', () async {
    final repository = _ScriptedRepository([detail(running: false)]);
    final container = containerWith(repository);

    await container.read(runDetailProvider(7).future);

    expect(repository.calls, 1);
  });

  test('⚠️ 정해진 횟수가 지나면 받은 것을 그대로 준다', () async {
    final repository = _ScriptedRepository([detail(running: true)]);
    final container = containerWith(repository);

    final result = await container.read(runDetailProvider(7).future);

    // 처음 한 번 + 기다린 세 번.
    expect(repository.calls, 4);
    expect(result.players.single.isRunning, isTrue);
  });
}

/// 차례로 답한다. 마지막 답은 계속 되풀이한다.
class _ScriptedRepository implements RunRecordRepository {
  _ScriptedRepository(this.answers);

  final List<RunDetail> answers;
  var calls = 0;

  @override
  Future<RunDetail> byRoom(int runningRoomId) async {
    final answer = answers[calls.clamp(0, answers.length - 1)];
    calls++;
    return answer;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => throw UnimplementedError();
}
