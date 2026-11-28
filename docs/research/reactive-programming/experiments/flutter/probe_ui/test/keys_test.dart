// Probe: does State follow its widget when siblings reorder?
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

final List<String> log = <String>[];

class Item extends StatefulWidget {
  const Item(this.label, {super.key});
  final String label;
  @override
  State<Item> createState() => ItemState();
}

class ItemState extends State<Item> {
  late final String bornAs; // the label this State was created for
  @override
  void initState() {
    super.initState();
    bornAs = widget.label;
    log.add('init ${widget.label}');
  }

  @override
  void dispose() {
    log.add('dispose $bornAs');
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}

Future<String> run(WidgetTester t, List<Widget> a, List<Widget> b) async {
  log.clear();
  Widget wrap(List<Widget> c) => Directionality(
    textDirection: TextDirection.ltr,
    child: Column(children: c),
  );
  await t.pumpWidget(wrap(a));
  log.clear();
  await t.pumpWidget(wrap(b));
  final String pairs = t
      .stateList<ItemState>(find.byType(Item))
      .map((ItemState s) => '${s.widget.label}<-${s.bornAs}')
      .join(' ');
  return '$pairs | ${log.join(', ')}';
}

void main() {
  testWidgets('reorder', (WidgetTester t) async {
    print(
      'no keys   : ${await run(t, const [Item('a'), Item('b'), Item('c')], const [Item('c'), Item('a'), Item('b')])}',
    );
    print(
      'ValueKey  : ${await run(t, const [Item('a', key: ValueKey('a')), Item('b', key: ValueKey('b')), Item('c', key: ValueKey('c'))], const [Item('c', key: ValueKey('c')), Item('a', key: ValueKey('a')), Item('b', key: ValueKey('b'))])}',
    );
    print(
      'mixed     : ${await run(t, const [Item('k1', key: ValueKey(1)), Item('u'), Item('k2', key: ValueKey(2))], const [Item('k2', key: ValueKey(2)), Item('u'), Item('k1', key: ValueKey(1))])}',
    );
  });

  testWidgets('reparent', (WidgetTester t) async {
    final GlobalKey g = GlobalKey();
    Widget tree(bool left, Key? k) => Directionality(
      textDirection: TextDirection.ltr,
      child: Row(
        children: <Widget>[
          Padding(
            padding: EdgeInsets.zero,
            child: left ? Item('x', key: k) : null,
          ),
          Center(child: left ? null : Item('x', key: k)),
        ],
      ),
    );
    for (final (String name, Key? k) in <(String, Key?)>[
      ('ValueKey ', const ValueKey('x')),
      ('GlobalKey', g),
    ]) {
      await t.pumpWidget(const SizedBox());
      log.clear();
      await t.pumpWidget(tree(true, k));
      await t.pumpWidget(tree(false, k));
      print('move $name: ${log.join(', ')}');
    }
  });
}
