import 'package:flutter_test/flutter_test.dart';
import 'package:gascheckerapp/reading_age.dart';

void main() {
  final now = DateTime(2026, 12, 14, 10, 0, 0);

  test('parses the detector DateTime format', () {
    expect(ReadingAge.parse('2026-12-14 09:19:08'), DateTime(2026, 12, 14, 9, 19, 8));
  });

  test('rejects missing, malformed and unsynced-clock values', () {
    expect(ReadingAge.parse(null), isNull);
    expect(ReadingAge.parse(18592), isNull);
    expect(ReadingAge.parse('not a date'), isNull);
    expect(ReadingAge.parse('1970-01-01 00:05:00'), isNull);
  });

  test('stale only after two minutes', () {
    expect(ReadingAge.isStale(now.subtract(const Duration(seconds: 119)), now), isFalse);
    expect(ReadingAge.isStale(now.subtract(const Duration(minutes: 3)), now), isTrue);
    expect(ReadingAge.isStale(null, now), isFalse);
  });

  test('a reading slightly in the future is treated as fresh', () {
    expect(ReadingAge.isStale(now.add(const Duration(seconds: 30)), now), isFalse);
    expect(ReadingAge.describe(now.add(const Duration(seconds: 30)), now), 'just now');
  });

  test('describes the age in plain words', () {
    expect(ReadingAge.describe(now.subtract(const Duration(seconds: 20)), now), 'just now');
    expect(ReadingAge.describe(now.subtract(const Duration(minutes: 16)), now), '16 min ago');
    expect(ReadingAge.describe(now.subtract(const Duration(hours: 3)), now), '3 h ago');
    expect(ReadingAge.describe(now.subtract(const Duration(days: 4)), now), '4 days ago');
  });

  test('old leak readings stop raising alerts after an hour', () {
    expect(ReadingAge.tooOldToAlert(now.subtract(const Duration(minutes: 59)), now), isFalse);
    expect(ReadingAge.tooOldToAlert(now.subtract(const Duration(hours: 2)), now), isTrue);
    expect(ReadingAge.tooOldToAlert(null, now), isFalse); // unknown time: still alert
  });
}
