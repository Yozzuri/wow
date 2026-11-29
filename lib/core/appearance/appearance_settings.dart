import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum GlassQualityLevel { low, medium, high, extreme, custom }

enum GlassStylePreset { clear, liquid }

enum GlassTarget {
  tabBar,
  appBar,
  cards,
  overlays,
  wordAnalysis,
  lyrics,
  videoSubtitles,
  controls,
  selectedTab,
}

bool glassTargetEnabled(AppearanceSettings settings, GlassTarget target) {
  if (!settings.glassEnabled) return false;
  switch (settings.glassQuality) {
    case GlassQualityLevel.low:
      return target == GlassTarget.tabBar;
    case GlassQualityLevel.medium:
      return target == GlassTarget.tabBar ||
          target == GlassTarget.appBar ||
          target == GlassTarget.overlays;
    case GlassQualityLevel.high:
      return target == GlassTarget.tabBar ||
          target == GlassTarget.appBar ||
          target == GlassTarget.overlays ||
          target == GlassTarget.cards ||
          target == GlassTarget.selectedTab;
    case GlassQualityLevel.extreme:
      return true;
    case GlassQualityLevel.custom:
      return settings.glassCustomTargets.contains(target);
  }
}

class AppearanceSettings {
  const AppearanceSettings({
    this.seedColorValue = 0xFF3F7CAC,
    this.themeMode = ThemeMode.system,
    this.backgroundPath,
    this.scrimEnabled = true,
    this.scrimOpacity = 0.5,
    this.glassEnabled = false,
    this.glassQuality = GlassQualityLevel.low,
    this.glassStyle = GlassStylePreset.clear,
    this.glassMotionEnabled = false,
    this.glassCustomTargets = const {
      GlassTarget.tabBar,
      GlassTarget.appBar,
      GlassTarget.overlays,
      GlassTarget.selectedTab,
    },
  });

  final int seedColorValue;
  final ThemeMode themeMode;
  final String? backgroundPath;
  final bool scrimEnabled;
  final double scrimOpacity;
  final bool glassEnabled;
  final GlassQualityLevel glassQuality;
  final GlassStylePreset glassStyle;
  final bool glassMotionEnabled;
  final Set<GlassTarget> glassCustomTargets;

  Color get seedColor => Color(seedColorValue);
  bool get hasBackground => (backgroundPath ?? '').isNotEmpty;

  AppearanceSettings copyWith({
    int? seedColorValue,
    ThemeMode? themeMode,
    String? backgroundPath,
    bool clearBackground = false,
    bool? scrimEnabled,
    double? scrimOpacity,
    bool? glassEnabled,
    GlassQualityLevel? glassQuality,
    GlassStylePreset? glassStyle,
    bool? glassMotionEnabled,
    Set<GlassTarget>? glassCustomTargets,
  }) => AppearanceSettings(
    seedColorValue: seedColorValue ?? this.seedColorValue,
    themeMode: themeMode ?? this.themeMode,
    backgroundPath: clearBackground
        ? null
        : (backgroundPath ?? this.backgroundPath),
    scrimEnabled: scrimEnabled ?? this.scrimEnabled,
    scrimOpacity: scrimOpacity ?? this.scrimOpacity,
    glassEnabled: glassEnabled ?? this.glassEnabled,
    glassQuality: glassQuality ?? this.glassQuality,
    glassStyle: glassStyle ?? this.glassStyle,
    glassMotionEnabled: glassMotionEnabled ?? this.glassMotionEnabled,
    glassCustomTargets: glassCustomTargets ?? this.glassCustomTargets,
  );

  Map<String, dynamic> toJson() => {
    'seedColorValue': seedColorValue,
    'themeMode': themeMode.name,
    'backgroundPath': backgroundPath,
    'scrimEnabled': scrimEnabled,
    'scrimOpacity': scrimOpacity,
    'glassEnabled': glassEnabled,
    'glassQuality': glassQuality.name,
    'glassStyle': glassStyle.name,
    'glassMotionEnabled': glassMotionEnabled,
    'glassCustomTargets': glassCustomTargets.map((e) => e.name).toList(),
  };

  factory AppearanceSettings.fromJson(Map<String, dynamic> json) {
    final modeName = json['themeMode'] as String? ?? 'system';
    return AppearanceSettings(
      seedColorValue: json['seedColorValue'] as int? ?? 0xFF3F7CAC,
      themeMode: ThemeMode.values.firstWhere(
        (mode) => mode.name == modeName,
        orElse: () => ThemeMode.system,
      ),
      backgroundPath: json['backgroundPath'] as String?,
      scrimEnabled: json['scrimEnabled'] as bool? ?? true,
      scrimOpacity: (json['scrimOpacity'] as num?)?.toDouble() ?? 0.5,
      glassEnabled: json['glassEnabled'] as bool? ?? false,
      glassQuality: GlassQualityLevel.values.firstWhere(
        (value) => value.name == (json['glassQuality'] as String? ?? 'low'),
        orElse: () => GlassQualityLevel.low,
      ),
      glassStyle: GlassStylePreset.values.firstWhere(
        (value) => value.name == (json['glassStyle'] as String? ?? 'clear'),
        orElse: () => GlassStylePreset.clear,
      ),
      glassMotionEnabled: json['glassMotionEnabled'] as bool? ?? false,
      glassCustomTargets: ((json['glassCustomTargets'] as List?)
                  ?.whereType<String>()
                  .map((name) => GlassTarget.values.firstWhere(
                        (value) => value.name == name,
                        orElse: () => GlassTarget.tabBar,
                      ))
                  .toSet()) ??
          const {
            GlassTarget.tabBar,
            GlassTarget.appBar,
            GlassTarget.overlays,
            GlassTarget.selectedTab,
          },
    );
  }
}

class AppearanceController extends StateNotifier<AppearanceSettings> {
  AppearanceController() : super(const AppearanceSettings()) {
    _load();
  }

  static const _prefsKey = 'appearance_v1';

  Future<void> _load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) {
      return;
    }
    try {
      state = AppearanceSettings.fromJson(
        (jsonDecode(raw) as Map).cast<String, dynamic>(),
      );
      if (state.hasBackground &&
          !await File(state.backgroundPath!).exists()) {
        state = state.copyWith(clearBackground: true);
      }
    } catch (_) {
      // Keep defaults when stored preferences are corrupted.
    }
  }

  Future<void> update(AppearanceSettings next) async {
    state = next;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKey, jsonEncode(next.toJson()));
  }

  Future<void> importBackgroundFromBytes(
    List<int> bytes,
    String extension,
  ) async {
    final base = await getApplicationDocumentsDirectory();
    final previous = state.backgroundPath;
    final safeExtension = extension.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '');
    final target = File(
      '${base.path}/background_${DateTime.now().millisecondsSinceEpoch}.${safeExtension.isEmpty ? 'jpg' : safeExtension}',
    );
    await target.writeAsBytes(bytes, flush: true);
    await update(state.copyWith(backgroundPath: target.path));
    if (previous != null && previous != target.path) {
      final oldFile = File(previous);
      if (await oldFile.exists()) {
        await oldFile.delete();
      }
    }
  }

  Future<void> clearBackground() async {
    final previous = state.backgroundPath;
    await update(state.copyWith(clearBackground: true));
    if (previous != null) {
      final file = File(previous);
      if (await file.exists()) {
        await file.delete();
      }
    }
  }
}

final appearanceProvider =
    StateNotifierProvider<AppearanceController, AppearanceSettings>(
      (ref) => AppearanceController(),
    );

const appearanceSeedColors = <int>[
  0xFF3F7CAC,
  0xFF00897B,
  0xFF2E7D32,
  0xFF6A4C93,
  0xFFE67E22,
  0xFFC62828,
  0xFFAD1457,
  0xFF455A64,
];
