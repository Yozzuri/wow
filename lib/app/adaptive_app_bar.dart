import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:liquid_glass_widgets/liquid_glass_widgets.dart';

import '../core/appearance/appearance_settings.dart';

class AdaptiveAppBar extends ConsumerWidget implements PreferredSizeWidget {
  const AdaptiveAppBar({
    super.key,
    required this.title,
    this.actions,
    this.leading,
    this.bottom,
    this.centerTitle,
  });

  final Widget title;
  final List<Widget>? actions;
  final Widget? leading;
  final PreferredSizeWidget? bottom;
  final bool? centerTitle;

  @override
  Size get preferredSize =>
      Size.fromHeight(56 + (bottom?.preferredSize.height ?? 0));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appearance = ref.watch(appearanceProvider);
    final useGlass = appearance.glassEnabled &&
        appearance.glassQuality != GlassQualityLevel.low;
    if (!useGlass) {
      return AppBar(
        title: title,
        actions: actions,
        leading: leading,
        bottom: bottom,
        centerTitle: centerTitle,
      );
    }
    return GlassAppBar(
      title: title,
      actions: actions,
      leading: leading,
      centerTitle: centerTitle ?? true,
      bottom: bottom,
    );
  }
}
