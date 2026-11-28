// Probe: how far do layout and paint spread from one changed leaf?
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

final Map<String, int> layouts = <String, int>{};
final Map<String, int> paints = <String, int>{};
void bump(Map<String, int> m, String k) =>
    m.update(k, (int n) => n + 1, ifAbsent: () => 1);

class Leaf extends LeafRenderObjectWidget {
  const Leaf(this.id, this.extent, {super.key});
  final String id;
  final double extent;
  @override
  RenderLeaf createRenderObject(BuildContext context) => RenderLeaf(id, extent);
  @override
  void updateRenderObject(BuildContext context, RenderLeaf r) =>
      r.extent = extent;
}

class RenderLeaf extends RenderBox {
  RenderLeaf(this.id, this._extent);
  final String id;
  double _extent;
  set extent(double v) {
    if (v == _extent) return; // the value-equality skip lives here
    _extent = v;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    bump(layouts, id);
    size = constraints.constrain(Size(_extent, _extent));
  }

  @override
  void paint(PaintingContext context, Offset offset) => bump(paints, id);
}

/// A pass-through parent that counts its own layouts.
class Counter extends SingleChildRenderObjectWidget {
  const Counter(this.id, {super.key, super.child});
  final String id;
  @override
  RenderCounter createRenderObject(BuildContext context) => RenderCounter(id);
}

class RenderCounter extends RenderProxyBox {
  RenderCounter(this.id);
  final String id;
  @override
  void performLayout() {
    bump(layouts, id);
    super.performLayout();
  }
}

Widget tree({double tight = 10, double loose = 10, bool boundary = false}) {
  const Widget other = Leaf('other', 10);
  return Directionality(
    textDirection: TextDirection.ltr,
    child: Align(
      // loose constraints below here; Align itself gets tight ones
      alignment: Alignment.topLeft,
      child: Counter(
        'above-row',
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            SizedBox(
              width: 20,
              height: 20,
              child: Leaf('tight', tight),
            ), // tight => boundary
            Leaf('loose', loose), // Row reads its size => not a boundary
            if (boundary) const RepaintBoundary(child: other) else other,
          ],
        ),
      ),
    ),
  );
}

Future<void> step(WidgetTester t, String what, Widget w) async {
  layouts.clear();
  paints.clear();
  await t.pumpWidget(w);
  print('${what.padRight(28)} layouts=$layouts paints=$paints');
}

void main() {
  testWidgets('dirty regions', (WidgetTester t) async {
    await t.pumpWidget(tree());
    await step(t, 'same values (no-op)', tree());
    await step(t, 'tight leaf changes', tree(tight: 15));
    await step(t, 'loose leaf changes', tree(tight: 15, loose: 15));
    await t.pumpWidget(tree(tight: 15, loose: 15, boundary: true));
    await step(
      t,
      'tight changes, other in RB',
      tree(tight: 12, loose: 15, boundary: true),
    );
  });
}
