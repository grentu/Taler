import 'dart:math' as math;

import 'package:flutter/rendering.dart' show RenderSliverList;
import 'package:material_ui/material_ui.dart';

/// Reversed, lazy chat list. Rows include dates, media and multiline text, so
/// estimating an offset from a fixed row height cannot locate a message.
class MessageTimeline extends StatefulWidget {
  final ScrollController controller;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;
  final EdgeInsets padding;
  final int? targetIndex;
  final int jumpRequest;

  const MessageTimeline({
    super.key,
    required this.controller,
    required this.itemCount,
    required this.itemBuilder,
    required this.padding,
    required this.targetIndex,
    required this.jumpRequest,
  });

  @override
  State<MessageTimeline> createState() => _MessageTimelineState();
}

class _MessageTimelineState extends State<MessageTimeline> {
  final _list = GlobalKey();
  int _revision = 0;

  @override
  void initState() {
    super.initState();
    _scheduleJump();
  }

  @override
  void didUpdateWidget(MessageTimeline oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.jumpRequest != oldWidget.jumpRequest ||
        widget.targetIndex != oldWidget.targetIndex) {
      _scheduleJump();
    }
  }

  // Seek within the actually laid-out range, then use the real row bounds.
  // Never inflate the cache or keep a GlobalKey for every chat message.
  void _scheduleJump() {
    final revision = ++_revision;
    final target = widget.targetIndex;
    if (target == null) return;
    double lower = 0;
    double? upper;
    var steps = 0;
    void seek(Duration _) {
      if (!mounted || revision != _revision || !widget.controller.hasClients) {
        return;
      }
      final list = _list.currentContext?.findRenderObject();
      if (list is! RenderSliverList || list.firstChild == null) return;
      final pos = widget.controller.position;
      final first = list.indexOf(list.firstChild!);
      final last = list.indexOf(list.lastChild!);
      if (target >= first && target <= last) {
        var row = list.firstChild!;
        while (list.indexOf(row) < target) {
          row = list.childAfter(row)!;
        }
        // In a reversed view offset 0 is the bottom. Keep the row out of
        // the floating header and the composer, even for an oversized bubble.
        final available = math.max(
          0.0,
          pos.viewportDimension - widget.padding.vertical,
        );
        final bottom = list.childScrollOffset(row)!;
        final height = row.size.height;
        final offset =
            bottom + (height - available) / (height > available ? 1 : 2);
        pos.jumpTo(offset.clamp(pos.minScrollExtent, pos.maxScrollExtent));
        return;
      }
      if (++steps > 24) return;
      if (target < first) {
        upper = pos.pixels;
      } else {
        lower = pos.pixels;
      }
      final high = upper ?? pos.maxScrollExtent;
      final guess =
          pos.maxScrollExtent * target / math.max(1, widget.itemCount - 1);
      final next = steps == 1 && guess > lower && guess <= high
          ? guess
          : (lower + high) / 2;
      if ((pos.pixels - next).abs() < 0.5) return;
      pos.jumpTo(next.clamp(pos.minScrollExtent, pos.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback(seek);
    }

    WidgetsBinding.instance.addPostFrameCallback(seek);
  }

  @override
  Widget build(BuildContext context) {
    return NotificationListener<ScrollStartNotification>(
      onNotification: (event) {
        if (event.dragDetails != null) _revision++;
        return false;
      },
      child: CustomScrollView(
        controller: widget.controller,
        reverse: true,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverPadding(
            padding: widget.padding,
            sliver: SliverList.builder(
              key: _list,
              itemCount: widget.itemCount,
              itemBuilder: widget.itemBuilder,
            ),
          ),
        ],
      ),
    );
  }
}
