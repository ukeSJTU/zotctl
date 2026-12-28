///|
/// Parse IMF-fixdate in UTC without consulting the host locale or time zone.
fn http_delay(s : String, now : Int64) -> Int64? {
  guard s.length() == 29 &&
    s.split(" ").to_array() is [weekday, dd, month, yyyy, time, "GMT"] &&
    time.split(":").to_array() is [hh, mm, ss] &&
    dd.length() == 2 &&
    yyyy.length() == 4 &&
    hh.length() == 2 &&
    mm.length() == 2 &&
    ss.length() == 2 &&
    decimal(dd) is Some(day) &&
    decimal(yyyy) is Some(year) &&
    year >= 1 &&
    decimal(hh) is Some(hour) &&
    hour < 24 &&
    decimal(mm) is Some(minute) &&
    minute < 60 &&
    decimal(ss) is Some(second) &&
    second <= 60 else {
    return None
  }
  let months = [
    "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov",
    "Dec",
  ]
  guard months.search(month.to_owned()) is Some(index) else { return None }
  let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
  let lengths = [
    31,
    if leap {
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
  guard day >= 1 && day <= lengths[index] else { return None }
  // A UTC leap second is the final second of a month. POSIX timestamps
  // represent it at the following midnight.
  if second == 60 && (hour != 23 || minute != 59 || day != lengths[index]) {
    return None
  }
  // Jan 1, 0001 was Monday. 719162 days precede the Unix epoch.
  let y = year - 1
  let mut days = y * 365 + y / 4 - y / 100 + y / 400 + day - 1
  for i in 0..<index {
    days += lengths[i]
  }
  let weekdays = ["Mon,", "Tue,", "Wed,", "Thu,", "Fri,", "Sat,", "Sun,"]
  guard weekdays[days % 7][:] == weekday else { return None }
  let stamp = (days - 719162).to_int64() * 86400 +
    (hour * 3600 + minute * 60 + second).to_int64()
  Some(if stamp > now { stamp - now } else { 0L })
}
