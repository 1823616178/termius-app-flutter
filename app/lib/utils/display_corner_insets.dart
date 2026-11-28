import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

class DisplayCornerInsets {
  const DisplayCornerInsets({
    this.topLeft = 0,
    this.topRight = 0,
    this.bottomLeft = 0,
    this.bottomRight = 0,
  });

  static const zero = DisplayCornerInsets();

  final double topLeft;
  final double topRight;
  final double bottomLeft;
  final double bottomRight;

  static double _sanitizeRadius(Object? raw) {
    if (raw is num && raw.isFinite && raw > 0) {
      return raw.toDouble();
    }
    return 0;
  }

  factory DisplayCornerInsets.fromMap(Map<dynamic, dynamic> map) {
    return DisplayCornerInsets(
      topLeft: _sanitizeRadius(map['topLeft']),
      topRight: _sanitizeRadius(map['topRight']),
      bottomLeft: _sanitizeRadius(map['bottomLeft']),
      bottomRight: _sanitizeRadius(map['bottomRight']),
    );
  }

  static double _horizontalInsetForCorner(double radius, double verticalPadding) {
    if (radius <= 0 || verticalPadding >= radius) return 0;
    final dy = radius - verticalPadding;
    final arcInset = radius - math.sqrt(math.max(0.0, radius * radius - dy * dy));
    // Extra clearance accounts for continuous-curvature (squircle) display corners.
    return arcInset + 6.0;
  }

  /// Computes safe inner padding for a full-bleed mobile bottom navigation bar
  /// so its interactive items never clip into rounded display corners, even
  /// when system gesture indicator insets are 0 or smaller than the corner arc.
  EdgeInsets resolveBottomNavPadding({
    required EdgeInsets mediaPadding,
    bool? isMobileOverride,
    bool? isAndroidOverride,
  }) {
    final isMobile = isMobileOverride ?? (Platform.isAndroid || Platform.isIOS);
    final isAndroid = isAndroidOverride ?? Platform.isAndroid;
    if (!isMobile) {
      return EdgeInsets.only(
        left: mediaPadding.left,
        right: mediaPadding.right,
        bottom: mediaPadding.bottom,
      );
    }

    final reportedBottomMax = math.max(bottomLeft, bottomRight);
    final useAndroidFallback =
        isAndroid && reportedBottomMax <= 0 && mediaPadding.bottom > 0 && mediaPadding.bottom < 28;
    final effectiveLeft = bottomLeft > 0 ? bottomLeft : (useAndroidFallback ? 32.0 : 0.0);
    final effectiveRight = bottomRight > 0 ? bottomRight : (useAndroidFallback ? 32.0 : 0.0);
    final effectiveMax = math.max(effectiveLeft, effectiveRight);

    final double minBottom;
    if (effectiveMax > 0) {
      minBottom = math.max(12.0, effectiveMax * 0.36);
    } else if (isAndroid) {
      // Keep modest edge breathing room on Android devices that omit corner metrics.
      minBottom = mediaPadding.bottom == 0 ? 8.0 : 0.0;
    } else {
      minBottom = 0.0;
    }

    final safeBottom = math.max(mediaPadding.bottom, minBottom);
    final leftCorner = effectiveLeft > 0
        ? _horizontalInsetForCorner(effectiveLeft, safeBottom)
        : (isAndroid && safeBottom < 24 ? 8.0 : 0.0);
    final rightCorner = effectiveRight > 0
        ? _horizontalInsetForCorner(effectiveRight, safeBottom)
        : (isAndroid && safeBottom < 24 ? 8.0 : 0.0);

    return EdgeInsets.only(
      left: math.max(mediaPadding.left, leftCorner),
      right: math.max(mediaPadding.right, rightCorner),
      bottom: safeBottom,
    );
  }

  /// Minimum padding for SafeArea on mobile shells (landscape / drawer / wide).
  EdgeInsets resolveSafeAreaMinimum({
    required EdgeInsets mediaPadding,
    bool includeTop = true,
    bool includeLeft = true,
    bool includeRight = true,
    bool includeBottom = true,
    bool? isMobileOverride,
    bool? isAndroidOverride,
  }) {
    final bottomPadding = resolveBottomNavPadding(
      mediaPadding: mediaPadding,
      isMobileOverride: isMobileOverride,
      isAndroidOverride: isAndroidOverride,
    );

    final maxTop = math.max(topLeft, topRight);
    final safeTop = includeTop && maxTop > 0
        ? math.max(mediaPadding.top, maxTop * 0.28)
        : mediaPadding.top;

    final leftTopCorner = includeTop && topLeft > 0
        ? _horizontalInsetForCorner(topLeft, safeTop)
        : 0.0;
    final rightTopCorner = includeTop && topRight > 0
        ? _horizontalInsetForCorner(topRight, safeTop)
        : 0.0;

    return EdgeInsets.only(
      top: includeTop ? (safeTop > mediaPadding.top ? safeTop : 0.0) : 0.0,
      left: includeLeft ? math.max(bottomPadding.left, leftTopCorner) : 0.0,
      right: includeRight ? math.max(bottomPadding.right, rightTopCorner) : 0.0,
      bottom: includeBottom ? bottomPadding.bottom : 0.0,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is DisplayCornerInsets &&
            other.topLeft == topLeft &&
            other.topRight == topRight &&
            other.bottomLeft == bottomLeft &&
            other.bottomRight == bottomRight;
  }

  @override
  int get hashCode => Object.hash(topLeft, topRight, bottomLeft, bottomRight);
}
