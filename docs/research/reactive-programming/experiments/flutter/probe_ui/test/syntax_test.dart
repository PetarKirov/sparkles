// Probe: primary constructor + dot shorthands on a widget (Dart 3.13).
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class const Greeting({super.key, required final String name}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Row(
    mainAxisAlignment: .center, // dot shorthand for MainAxisAlignment.center
    children: [Text('hi $name', textDirection: .ltr)],
  );
}

void main() {
  testWidgets('syntax', (WidgetTester t) async {
    await t.pumpWidget(const Directionality(textDirection: .ltr, child: Greeting(name: 'D')));
    print('found: ${find.text('hi D').evaluate().length}');
  });
}
