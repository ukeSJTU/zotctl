///|
fn year_start(year : Int32) -> Int64 {
  let y = year - 1
  (y * 365 + y / 4 - y / 100 + y / 400 - 719162).to_int64() * 86400
}

///|
fn leap_year(year : Int32) -> Bool {
  year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

///|
let month_names : Array[String] = [
  "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
]

///|
/// Gregorian month sizes in calendar order.
///
/// ```mbt check
/// test {
///   assert_eq(@httpdate.month_lengths(2024)[1], 29)
/// }
/// ```
pub fn month_lengths(year : Int32) -> Array[Int32] {
  [
    31,
    if leap_year(year) {
      29
    } else {
      28
    },
    31,
    30,
    31,
    30,
    31,
    31,
    30,
    31,
    30,
    31,
  ]
}

///|
fn time_parts(time : StringView) -> (Int32, Int32, Int32)? {
  guard time.split(":").to_array() is [h, m, s] &&
    h.length() == 2 &&
    m.length() == 2 &&
    s.length() == 2 &&
    decimal(h) is Some(hour) &&
    hour < 24 &&
    decimal(m) is Some(minute) &&
    minute < 60 &&
    decimal(s) is Some(second) &&
    second <= 60 else {
    return None
  }
  Some((hour, minute, second))
}

///|
// Compare calendar dates, not a fixed number of seconds: the number
// of intervening leap days varies across the fifty-year window.
fn rolling_year(
  now : Int64,
  yy : Int32,
  month : Int32,
  day : Int32,
  time : StringView,
) -> Int32? {
  guard now >= year_start(1) &&
    now < year_start(9950) &&
    time_parts(time) is Some((hour, minute, second)) else {
    return None
  }
  let mut current = (now / 31556952).to_int() + 1970
  while year_start(current) > now {
    current -= 1
  }
  while year_start(current + 1) <= now {
    current += 1
  }
  let cutoff = current + 50
  let candidate = cutoff / 100 * 100 + yy
  let elapsed = (now - year_start(current)).to_int()
  let mut today = elapsed / 86400 + 1
  let mut this_month = 0
  for length in month_lengths(current) {
    if today <= length {
      break
    }
    today -= length
    this_month += 1
  }
  let later = month > this_month ||
    (
      month == this_month &&
      (
        day > today ||
        (day == today && hour * 3600 + minute * 60 + second > elapsed % 86400)
      )
    )
  Some(
    if candidate > cutoff || (candidate == cutoff && later) {
      candidate - 100
    } else {
      candidate
    },
  )
}

///|
/// Validate a UTC HTTP-date (including both obsolete wire formats) and
/// return its delay in seconds from the given Unix timestamp, or zero if past.
///
/// ```mbt check
/// test {
///   assert_eq(
///     @httpdate.retry_after_seconds("Thu, 01 Jan 2026 00:00:02 GMT", 1767225600L),
///     Some(2L),
///   )
/// }
/// ```
pub fn retry_after_seconds(s : String, now : Int64) -> Int64? {
  if s.length() == 29 {
    return fixed_delay(s, now)
  }
  match s.split(" ").to_array() {
    [weekday, month, "", d, time, year] if d.length() == 1 =>
      fixed_delay("\{weekday}, 0\{d} \{month} \{year} \{time} GMT", now)
    [weekday, month, dd, time, year] =>
      fixed_delay("\{weekday}, \{dd} \{month} \{year} \{time} GMT", now)
    [weekday, date, time, "GMT"] => {
      let names = [
        "Monday,", "Tuesday,", "Wednesday,", "Thursday,", "Friday,", "Saturday,",
        "Sunday,",
      ]
      guard names.contains(weekday.to_owned()) &&
        date.split("-").to_array() is [dd, month, yy] &&
        yy.length() == 2 &&
        decimal(yy) is Some(short) &&
        decimal(dd) is Some(day) &&
        day <= 31 &&
        month_names.search(month.to_owned()) is Some(index) &&
        rolling_year(now, short, index, day, time) is Some(year) else {
        return None
      }
      fixed_delay("\{weekday[:3]}, \{dd} \{month} \{year} \{time} GMT", now)
    }
    _ => None
  }
}

///|
fn fixed_delay(s : String, now : Int64) -> Int64? {
  guard s.length() == 29 &&
    s.split(" ").to_array() is [weekday, dd, month, yyyy, time, "GMT"] &&
    time_parts(time) is Some((hour, minute, second)) &&
    dd.length() == 2 &&
    yyyy.length() == 4 &&
    decimal(dd) is Some(day) &&
    decimal(yyyy) is Some(year) &&
    year >= 1 &&
    month_names.search(month.to_owned()) is Some(index) else {
    return None
  }
  let lengths = month_lengths(year)
  guard day >= 1 && day <= lengths[index] else { return None }
  // A UTC leap second is the final second of a month. POSIX timestamps
  // represent it at the following midnight.
  if second == 60 && (hour != 23 || minute != 59 || day != lengths[index]) {
    return None
  }
  // Jan 1, 0001 was Monday. 719162 days precede the Unix epoch.
  let mut days = (year_start(year) / 86400).to_int() + 719162 + day - 1
  for i in 0..<index {
    days += lengths[i]
  }
  let weekdays = ["Mon,", "Tue,", "Wed,", "Thu,", "Fri,", "Sat,", "Sun,"]
  guard weekdays[days % 7][:] == weekday else { return None }
  let stamp = (days - 719162).to_int64() * 86400 +
    (hour * 3600 + minute * 60 + second).to_int64()
  Some(if stamp > now { stamp - now } else { 0L })
}

///|
fn decimal(text : StringView) -> Int32? {
  guard !text.is_empty() && text.iter().all(c => c is ('0'..<='9')) else {
    return None
  }
  Some(@string.parse_int(text, radix=10)) catch {
    _ => None
  }
}
