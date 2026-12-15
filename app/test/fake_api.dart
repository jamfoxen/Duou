import 'package:duou/ai/api.dart';
import 'package:duou/ai/blocks.dart';

/// Stands in for the server in widget tests: signed in, empty memory, one canned answer.
class FakeApi extends DuouApi {
  final sent = <String>[];

  @override
  Future<bool> health() async => true;

  @override
  Future<bool> restore() async => signedIn.value = true;

  @override
  Future<Map<String, dynamic>> me() async => {'email': 'me@test.local', 'owner': true, 'settings': <String, dynamic>{}};

  @override
  Future<Map<String, dynamic>> memory() async => {'facts': [], 'threads': []};

  @override
  Future<HomeData> home() async => (
        approvals: <ApprovalEvent>[],
        brief: [
          (text: 'Check-in for Berlin opens at 10:05.', chip: (label: 'window seat', prompt: 'Check in for Berlin with a window seat', chatId: null)),
        ],
        done: <({String chatId, String done, String headline})>[],
        news: <NewsItem>[],
      );

  @override
  Stream<AiEvent> chat(String message, {String? chatId, List<Picked> attachments = const [], String? where}) async* {
    sent.add(message);
    yield const ChatStarted('c2', 'cloud');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    yield const StepEvent('Signed in to Tamo');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    yield AnswerEvent(Answer(
      done: 'Checked your grades',
      headline: 'Two new marks since Monday.',
      mood: Mood.happy,
      blocks: [
        TableBlock('This semester', [GradeRow('Maths', '9  8  10', '9.0', isNew: true)]),
        StatBlock('Overall average', '8.7', 'Up 0.2 since last month'),
      ],
    ));
  }
}
