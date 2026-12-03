import 'package:flutter/gestures.dart';

import '../theme/flutter_material.dart';

class TerminalExtraKeysScrollView extends StatefulWidget {
  const TerminalExtraKeysScrollView({super.key, required this.children});

  final List<Widget> children;

  @override
  State<TerminalExtraKeysScrollView> createState() =>
      _TerminalExtraKeysScrollViewState();
}

class _TerminalExtraKeysScrollViewState
    extends State<TerminalExtraKeysScrollView> {
  final _scrollController = ScrollController();

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  void _scrollBy(double delta) {
    final position = _scrollController.position;
    if (!position.hasContentDimensions) return;
    final next = (position.pixels + delta).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if (next == position.pixels) return;
    _scrollController.jumpTo(next);
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dx != 0 ||
        event.scrollDelta.dy == 0 ||
        !_scrollController.hasClients) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (_) {
      _scrollBy(event.scrollDelta.dy);
    });
  }

  @override
  Widget build(BuildContext context) {
    final behavior = ScrollConfiguration.of(context);
    final dragDevices = <PointerDeviceKind>{
      ...behavior.dragDevices,
      PointerDeviceKind.mouse,
    };
    return Listener(
      onPointerSignal: _handlePointerSignal,
      child: ScrollConfiguration(
        behavior: behavior.copyWith(dragDevices: dragDevices),
        child: ListView(
          controller: _scrollController,
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          children: widget.children,
        ),
      ),
    );
  }
}
