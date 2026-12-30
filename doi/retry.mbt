///|
let backoff : ReadOnlyArray[Int32] = [500, 1000]

///|
fn retryable_status(status : Int32) -> Bool {
  status is (429 | 502 | 503 | 504)
}

///|
type Attempt = Result[(@http.ResponseHeader, Bytes?), AttemptError]

///|
priv enum Dispatch {
  Attempted(Attempt)
  Cooling(BigInt)
}

///|
async fn Resolver::dispatch(self : Resolver, target : Target) -> Dispatch {
  for spent = 0 {
    let ms = self.remaining_ms(target.source)
    if ms == 0N {
      if self.request_in_slot(target) is Some(attempt) {
        return Attempted(attempt)
      }
      continue spent
    }
    if ms > BigInt::from_int(30000 - spent) {
      return Cooling(ms)
    }
    let wait_ms = ms.to_int()
    (self.wait)(wait_ms)
    continue spent + wait_ms
  }
}

///|
fn Resolver::remaining_ms(self : Resolver, service : Source) -> BigInt {
  guard self.cooldowns.get(service.host()) is Some(end) else { return 0N }
  let now = BigInt::from_int64((self.now_ms)())
  if end > now {
    end - now
  } else {
    0N
  }
}

///|
fn Resolver::record_retry_after(
  self : Resolver,
  service : Source,
  value : String?,
) -> Bool {
  guard value is Some(raw) else { return false }
  let header = raw.trim(chars=" \t")
  let stamp = (self.now_ms)()
  let now = BigInt::from_int64(stamp)
  let end = if ascii_digits(header) {
    let seconds = @string.parse_bigint(header, radix=10) catch {
      _ => return false
    }
    now + seconds * 1000
  } else {
    let utc = stamp / 1000
    guard @httpdate.retry_after_seconds(header.to_owned(), utc) is Some(delay) else {
      return false
    }
    BigInt::from_int64(utc + delay) * 1000
  }
  let key = service.host()
  if end > self.cooldowns.get(key).unwrap_or(now) {
    self.cooldowns[key] = end
  }
  true
}

///|
fn rounded_seconds(ms : BigInt) -> BigInt {
  (ms + 999) / 1000
}
