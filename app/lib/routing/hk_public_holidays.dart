/// Pure-Dart Hong Kong gazetted public holiday detection (2026–2027).
///
/// Automatically treats every Sunday as a public holiday / holiday timetable
/// day, plus the HKSAR gazetted general holidays for 2026 and 2027.
library;

/// HKSAR gazetted public holidays (`YYYY-MM-DD`) for 2026 and 2027 (excl. Sundays
/// which are matched directly via `DateTime.weekday == DateTime.sunday`).
const Set<String> kHkPublicHolidays2026To2027 = {
  // 2026
  '2026-01-01', // New Year's Day
  '2026-02-17', // Lunar New Year's Day
  '2026-02-18', // Second day of Lunar New Year
  '2026-02-19', // Third day of Lunar New Year
  '2026-04-03', // Good Friday
  '2026-04-04', // The day following Good Friday
  '2026-04-06', // The day following Ching Ming Festival
  '2026-04-07', // The day following Easter Monday
  '2026-05-01', // Labour Day
  '2026-05-25', // The day following the Birthday of the Buddha
  '2026-06-19', // Tuen Ng Festival
  '2026-07-01', // HKSAR Establishment Day
  '2026-09-26', // The day following the Chinese Mid-Autumn Festival
  '2026-10-01', // National Day
  '2026-10-19', // The day following Chung Yeung Festival
  '2026-12-25', // Christmas Day
  '2026-12-26', // The first weekday after Christmas Day
  // 2027
  '2027-01-01', // New Year's Day
  '2027-02-06', // Lunar New Year's Day
  '2027-02-08', // Third day of Lunar New Year
  '2027-02-09', // Fourth day of Lunar New Year
  '2027-03-26', // Good Friday
  '2027-03-27', // The day following Good Friday
  '2027-03-29', // Easter Monday
  '2027-04-05', // Ching Ming Festival
  '2027-05-01', // Labour Day
  '2027-05-13', // The Birthday of the Buddha
  '2027-06-09', // Tuen Ng Festival
  '2027-07-01', // HKSAR Establishment Day
  '2027-09-16', // The day following the Chinese Mid-Autumn Festival
  '2027-10-01', // National Day
  '2027-10-08', // Chung Yeung Festival
  '2027-12-25', // Christmas Day
  '2027-12-27', // The first weekday after Christmas Day
};

/// Returns `true` when [date] falls on a Sunday or a 2026–2027 HKSAR gazetted
/// public holiday.
bool isHkPublicHolidayOrSunday(DateTime date) {
  if (date.weekday == DateTime.sunday) return true;
  final y = date.year.toString().padLeft(4, '0');
  final m = date.month.toString().padLeft(2, '0');
  final d = date.day.toString().padLeft(2, '0');
  return kHkPublicHolidays2026To2027.contains('$y-$m-$d');
}
