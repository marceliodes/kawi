/// Represents a canonical character-level position inside a document.
///
/// Anchored by chapter index, paragraph index, and character offset within
/// that paragraph's plain text so positions survive font size, column width,
/// or window resize changes.
class ReadingAnchor implements Comparable<ReadingAnchor> {
  const ReadingAnchor({
    required this.chapterIndex,
    required this.paragraphIndex,
    required this.charOffset,
  });

  final int chapterIndex;
  final int paragraphIndex;
  final int charOffset;

  @override
  int compareTo(ReadingAnchor other) {
    if (chapterIndex != other.chapterIndex) {
      return chapterIndex.compareTo(other.chapterIndex);
    }
    if (paragraphIndex != other.paragraphIndex) {
      return paragraphIndex.compareTo(other.paragraphIndex);
    }
    return charOffset.compareTo(other.charOffset);
  }

  bool operator <(ReadingAnchor other) => compareTo(other) < 0;
  bool operator <=(ReadingAnchor other) => compareTo(other) <= 0;
  bool operator >(ReadingAnchor other) => compareTo(other) > 0;
  bool operator >=(ReadingAnchor other) => compareTo(other) >= 0;

  ReadingAnchor copyWith({
    int? chapterIndex,
    int? paragraphIndex,
    int? charOffset,
  }) {
    return ReadingAnchor(
      chapterIndex: chapterIndex ?? this.chapterIndex,
      paragraphIndex: paragraphIndex ?? this.paragraphIndex,
      charOffset: charOffset ?? this.charOffset,
    );
  }

  Map<String, dynamic> toJson() => {
    'chapterIndex': chapterIndex,
    'paragraphIndex': paragraphIndex,
    'charOffset': charOffset,
  };

  factory ReadingAnchor.fromJson(Map<String, dynamic> json) => ReadingAnchor(
    chapterIndex: json['chapterIndex'] as int,
    paragraphIndex: json['paragraphIndex'] as int,
    charOffset: json['charOffset'] as int,
  );

  @override
  String toString() =>
      'ReadingAnchor(ch: $chapterIndex, P: $paragraphIndex, offset: $charOffset)';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is ReadingAnchor &&
          runtimeType == other.runtimeType &&
          chapterIndex == other.chapterIndex &&
          paragraphIndex == other.paragraphIndex &&
          charOffset == other.charOffset;

  @override
  int get hashCode => Object.hash(chapterIndex, paragraphIndex, charOffset);
}
