import 'package:duou/components.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('leading commands are each highlighted, and only at the start', () {
    final span = commandSpan('/temp /computer open /temp x', const TextStyle(), const Color(0xFF0000FF))!;
    final parts = span.children!.cast<TextSpan>().map((s) => s.text).toList();
    expect(parts, ['/temp', ' /computer', ' open /temp x']);
    expect(commandSpan('/temporary', const TextStyle(), const Color(0xFF0000FF)), isNull);
    expect(commandSpan('hi /temp', const TextStyle(), const Color(0xFF0000FF)), isNull);
  });
}
