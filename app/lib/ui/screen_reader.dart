import 'package:flutter/semantics.dart';
import 'package:flutter/widgets.dart';

extension ScreenReader on BuildContext {
  bool get needsLiveRegion =>
      MediaQuery.accessibleNavigationOf(this) &&
      !MediaQuery.supportsAnnounceOf(this);

  // Each page decides when to announce and how to handle unsupported platforms.
  Future<void> announceToScreenReader(String message) =>
      SemanticsService.sendAnnouncement(
        View.of(this),
        message,
        Directionality.of(this),
      );
}
