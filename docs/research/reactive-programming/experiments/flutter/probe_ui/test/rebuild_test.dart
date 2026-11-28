// Probe: which children rebuild when a parent calls setState?
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

final Map<String, int> builds = <String, int>{};

class Counted extends StatelessWidget {
  const Counted(this.label, {super.key});
  final String label;
  @override
  Widget build(BuildContext context) {
    builds.update(label, (int n) => n + 1, ifAbsent: () => 1);
    return const SizedBox();
  }
}

class Parent extends StatefulWidget {
  const Parent({super.key});
  @override
  State<Parent> createState() => ParentState();
}

class ParentState extends State<Parent> {
  final Widget cached = Counted('cached'); // not const, but the same instance
  void poke() => setState(() {});
  @override
  Widget build(BuildContext context) => Column(
    children: <Widget>[
      const Counted('const'),
      cached,
      Counted('fresh'), // a new, field-for-field equal instance every build
    ],
  );
}

void main() {
  testWidgets('const and cached children are not rebuilt', (
    WidgetTester t,
  ) async {
    await t.pumpWidget(
      const Directionality(textDirection: TextDirection.ltr, child: Parent()),
    );
    for (var i = 0; i < 3; i++) {
      t.state<ParentState>(find.byType(Parent)).poke();
      await t.pump();
    }
    print('builds after 1 mount + 3 setState: $builds');
  });
}
