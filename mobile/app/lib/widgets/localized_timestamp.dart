import 'package:flutter/material.dart';

/// A compact, localized timestamp derived solely from a stored creation time.
///
/// Today's values render as a localized time only; earlier values render a localized
/// full date and time. The 12/24-hour choice follows the platform preference via
/// [MediaQuery.alwaysUse24HourFormat]. Uses Flutter's built-in [MaterialLocalizations]
/// so no extra formatting dependency or app-level localization migration is required.
///
/// [createdAtMillis] must be a positive stored value; it is never substituted with the
/// current time, a delivery time, or a fabricated value. Shared by the conversation
/// detail message tiles and the inbox conversation rows so both read consistently.
String localizedCompactTimestamp(BuildContext context, int createdAtMillis) {
  final DateTime when = DateTime.fromMillisecondsSinceEpoch(createdAtMillis);
  final MaterialLocalizations localizations = MaterialLocalizations.of(context);
  final bool use24Hour = MediaQuery.of(context).alwaysUse24HourFormat;
  final String time = localizations.formatTimeOfDay(
    TimeOfDay.fromDateTime(when),
    alwaysUse24HourFormat: use24Hour,
  );
  final DateTime now = DateTime.now();
  final bool isToday =
      when.year == now.year && when.month == now.month && when.day == now.day;
  return isToday ? time : '${localizations.formatFullDate(when)} · $time';
}
