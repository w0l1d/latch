import 'package:flutter/material.dart';

/// A full-height body that keeps its portrait layout but scrolls when the
/// viewport is too short.
///
/// Screens built as a `Column` with `Spacer`s assume leftover vertical space.
/// Portrait has plenty, but landscape, split screen, or an open keyboard can
/// shrink the viewport until the column overflows. Wrapping the column in a
/// scroll view with a minimum height equal to the viewport preserves the
/// portrait look (spacers still pin actions to the bottom) while letting a
/// short viewport scroll instead of throwing a `RenderFlex` overflow.
class LatchScrollBody extends StatelessWidget {
  const LatchScrollBody({super.key, this.padding, required this.child});

  final EdgeInsetsGeometry? padding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final content = padding == null
        ? child
        : Padding(padding: padding!, child: child);
    return LayoutBuilder(
      builder: (context, viewport) => SingleChildScrollView(
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: viewport.maxHeight),
          child: IntrinsicHeight(child: content),
        ),
      ),
    );
  }
}
