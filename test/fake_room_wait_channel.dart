import 'dart:async';

import 'package:runiverse/core/network/ws_client.dart';
import 'package:runiverse/core/network/ws_message.dart';
import 'package:runiverse/features/session/domain/room_wait_channel.dart';

/// 대기 연결 가짜. 보낸 것을 적고, 서버 답은 테스트가 넣는다.
class FakeRoomWaitChannel implements RoomWaitChannel {
  FakeRoomWaitChannel();

  /// 만들면서 [made]에 넣는다. 팩토리가 몇 번 불렸는지 테스트가 본다.
  factory FakeRoomWaitChannel.into(List<FakeRoomWaitChannel> made) {
    final channel = FakeRoomWaitChannel();
    made.add(channel);
    return channel;
  }

  final states_ = StreamController<WsConnectionState>.broadcast();
  final events_ = StreamController<WaitEvent>.broadcast();
  final errors_ = StreamController<WsErrorCode>.broadcast();

  /// `RUNNING_WAIT`을 보낸 방들.
  final waits = <int>[];

  /// `RUNNING_LEAVE`를 보낸 방들.
  final leaves = <int>[];

  /// [leave]가 차례로 돌려줄 답. 비면 [LeaveConfirmed].
  final leaveOutcomes = <LeaveOutcome>[];

  var closed = false;

  @override
  Stream<WsConnectionState> get states => states_.stream;

  @override
  Stream<WaitEvent> get events => events_.stream;

  @override
  Stream<WsErrorCode> get errors => errors_.stream;

  @override
  Future<void> wait(int runningRoomId) async => waits.add(runningRoomId);

  @override
  Future<LeaveOutcome> leave(int runningRoomId) async {
    leaves.add(runningRoomId);
    return leaveOutcomes.isEmpty
        ? const LeaveConfirmed()
        : leaveOutcomes.removeAt(0);
  }

  @override
  Future<void> close() async => closed = true;
}
