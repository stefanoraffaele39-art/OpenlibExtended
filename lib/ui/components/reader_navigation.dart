// Flutter imports:
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

// Project imports:
import 'package:openlib/services/database.dart' show MyLibraryDb;

/// How the built-in readers (EPUB and PDF) turn pages.
///
/// [tapPaging] on: tapping the left/right edge of the screen moves one
/// page and swiping/scrolling is disabled (like Mihon). Off: the classic
/// continuous scroll.
///
/// [rtl] decides which edge means "next": left-to-right (Western) books
/// advance on the right edge, right-to-left (Eastern/manga) on the left.
class ReaderNavSettings {
  const ReaderNavSettings({this.tapPaging = true, this.rtl = false});

  final bool tapPaging;
  final bool rtl;

  static const _tapKey = 'readerTapPaging';
  static const _rtlKey = 'readerRtl';

  ReaderNavSettings copyWith({bool? tapPaging, bool? rtl}) =>
      ReaderNavSettings(
        tapPaging: tapPaging ?? this.tapPaging,
        rtl: rtl ?? this.rtl,
      );

  static Future<ReaderNavSettings> load() async {
    try {
      final db = MyLibraryDb.instance;
      final tap = await db.getPreference(_tapKey).catchError((_) => null);
      final rtl = await db.getPreference(_rtlKey).catchError((_) => null);
      return ReaderNavSettings(
        // Tap paging is the default; only an explicit 0 turns it off.
        tapPaging: tap != 0,
        rtl: rtl == 1,
      );
    } catch (_) {
      return const ReaderNavSettings();
    }
  }

  Future<void> save() async {
    try {
      final db = MyLibraryDb.instance;
      await db.savePreference(_tapKey, tapPaging);
      await db.savePreference(_rtlKey, rtl);
    } catch (_) {
      // Preferences are best-effort; the reader keeps working.
    }
  }
}

/// App-bar button with the page-turning options.
class ReaderNavMenuButton extends StatelessWidget {
  const ReaderNavMenuButton({
    super.key,
    required this.settings,
    required this.onChanged,
  });

  final ReaderNavSettings settings;
  final ValueChanged<ReaderNavSettings> onChanged;

  @override
  Widget build(BuildContext context) {
    final iconColor = Theme.of(context).colorScheme.tertiary;
    return PopupMenuButton<String>(
      tooltip: 'Page turning',
      icon: Icon(Icons.auto_stories, color: iconColor),
      onSelected: (value) {
        switch (value) {
          case 'tap':
            onChanged(settings.copyWith(tapPaging: true));
          case 'scroll':
            onChanged(settings.copyWith(tapPaging: false));
          case 'ltr':
            onChanged(settings.copyWith(rtl: false));
          case 'rtl':
            onChanged(settings.copyWith(rtl: true));
        }
      },
      itemBuilder: (context) => [
        const PopupMenuItem<String>(
            enabled: false, height: 32, child: Text('Navigation')),
        CheckedPopupMenuItem<String>(
          value: 'tap',
          checked: settings.tapPaging,
          child: const Text('Pages (tap to turn)'),
        ),
        CheckedPopupMenuItem<String>(
          value: 'scroll',
          checked: !settings.tapPaging,
          child: const Text('Continuous scroll'),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem<String>(
            enabled: false, height: 32, child: Text('Reading direction')),
        CheckedPopupMenuItem<String>(
          value: 'ltr',
          checked: !settings.rtl,
          child: const Text('Left to right (Western)'),
        ),
        CheckedPopupMenuItem<String>(
          value: 'rtl',
          checked: settings.rtl,
          child: const Text('Right to left (Eastern)'),
        ),
      ],
    );
  }
}

/// Turns taps on the left / right edge of [child] into page turns.
///
/// It listens with raw pointer events instead of a gesture recognizer, so
/// it never enters the gesture arena: text selection, links and pinch
/// zoom underneath keep working. A tap is a short press that barely
/// moves; long presses and drags are ignored.
class TapPagingDetector extends StatefulWidget {
  const TapPagingDetector({
    super.key,
    required this.enabled,
    required this.rtl,
    required this.onNext,
    required this.onPrevious,
    required this.child,
    this.edgeFraction = 0.33,
  });

  final bool enabled;
  final bool rtl;
  final VoidCallback onNext;
  final VoidCallback onPrevious;
  final Widget child;

  /// Width of each tappable edge zone, as a fraction of the screen.
  /// The middle band is left alone.
  final double edgeFraction;

  @override
  State<TapPagingDetector> createState() => _TapPagingDetectorState();
}

class _TapPagingDetectorState extends State<TapPagingDetector> {
  Offset? _downPosition;
  DateTime? _downTime;

  static const _maxTapDuration = Duration(milliseconds: 300);
  static const _maxTapTravel = 12.0;

  void _onDown(PointerDownEvent e) {
    _downPosition = e.position;
    _downTime = DateTime.now();
  }

  void _onUp(PointerUpEvent e) {
    final down = _downPosition;
    final time = _downTime;
    _downPosition = null;
    _downTime = null;
    if (!widget.enabled || down == null || time == null) return;
    if (DateTime.now().difference(time) > _maxTapDuration) return;
    if ((e.position - down).distance > _maxTapTravel) return;

    final box = context.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final local = box.globalToLocal(e.position);
    final width = box.size.width;
    final inLeft = local.dx < width * widget.edgeFraction;
    final inRight = local.dx > width * (1 - widget.edgeFraction);
    if (!inLeft && !inRight) return;

    // Western: right edge = next. Eastern (RTL): left edge = next.
    final next = widget.rtl ? inLeft : inRight;
    if (next) {
      widget.onNext();
    } else {
      widget.onPrevious();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: _onDown,
      onPointerUp: _onUp,
      onPointerCancel: (_) {
        _downPosition = null;
        _downTime = null;
      },
      child: widget.child,
    );
  }
}
