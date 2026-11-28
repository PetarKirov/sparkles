// Probe: is an (analyzer-rejected) operator== override still honoured?
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

int builds = 0;

class Eq extends StatelessWidget {
  const Eq(this.text, {super.key});
  final String text;
  @override
  // ignore: invalid_override_of_non_virtual_member
  bool operator ==(Object other) => other is Eq && other.text == text;
  @override
  // ignore: invalid_override_of_non_virtual_member
  int get hashCode => text.hashCode;
  @override
  Widget build(BuildContext context) {
    builds++;
    return const SizedBox();
  }
}

void main() {
  testWidgets('equality skip', (WidgetTester t) async {
    for (var i = 0; i < 4; i++) {
      await t.pumpWidget(Eq(['x'].join())); // a fresh, equal instance each pump
    }
    print('Eq builds over 4 pumps: $builds');
  });
}
