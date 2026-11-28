import 'package:flutter/widgets.dart';

class Label extends StatelessWidget {
  const Label(this.text, {super.key});
  final String text;
  @override
  bool operator ==(Object other) => other is Label && other.text == text;
  @override
  int get hashCode => text.hashCode;
  @override
  Widget build(BuildContext context) => Text(text);
}
