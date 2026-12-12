import 'package:material_ui/material_ui.dart';

import '../../core/storage/taler_models.dart';

/// Local, literal search. Use the original text's UTF-16 offsets when rendering
/// matches; lowercasing a copied string can change the number of code units.
class ChatSearch {
  final RegExp pattern;

  ChatSearch(String query)
    : pattern = RegExp(
        RegExp.escape(query.trim()).replaceAll(RegExp('[еёЕЁ]'), '[её]'),
        caseSensitive: false,
        unicode: true,
      );

  bool matches(TalerMessage message) =>
      pattern.hasMatch(message.text) ||
      message.attachments.any(
        (a) =>
            a.type == 'FILE' &&
            pattern.hasMatch(a.fileName ?? a.previewText ?? ''),
      );

  /// Split existing spans, not the backing message. Links keep their recognizer
  /// even when the match crosses a link boundary.
  List<InlineSpan> highlight(
    String text,
    List<TextSpan> spans,
    Color background,
  ) {
    final hits = pattern.allMatches(text).iterator;
    if (!hits.moveNext()) return spans;
    final result = <InlineSpan>[];
    var hasHit = true;
    var start = 0;
    for (final span in spans) {
      final end = start + span.text!.length;
      if (!hasHit || hits.current.start >= end) {
        result.add(span);
      } else {
        var offset = start;
        void append(int to, {bool matched = false}) {
          if (offset >= to) return;
          result.add(
            TextSpan(
              text: text.substring(offset, to),
              recognizer: span.recognizer,
              style: matched
                  ? (span.style ?? const TextStyle()).copyWith(
                      backgroundColor: background,
                    )
                  : span.style,
            ),
          );
          offset = to;
        }

        while (hasHit && hits.current.start < end) {
          final hit = hits.current;
          append(hit.start);
          append(hit.end.clamp(start, end), matched: true);
          if (hit.end > end) break;
          hasHit = hits.moveNext();
        }
        append(end);
      }
      start = end;
    }
    return result;
  }
}
