///|
let deadlines : Map[String, BigInt] = Map([])

///|
// The attempt returns None if a response extended the cooldown while
// acquiring a read slot or submission lock. Wait outside both gates.
async fn[T] Client::dispatch(
  self : Client,
  req : Request,
  status : Int32?,
  attempt : async () -> T?,
  before? : async () -> Unit,
) -> T {
  for spent = 0 {
    if before is Some(check) {
      check()
    }
    let ms = self.remaining()
    if ms == 0 {
      if attempt() is Some(reply) {
        break reply
      }
      continue spent
    }
    if ms > BigInt::from_int(30000 - spent) {
      raise diagnostic(
        HttpError,
        status?,
        delay=(ms + 999) / 1000,
        operation=req.operation,
      )
    }
    (self.wait)(ms.to_int())
    continue spent + ms.to_int()
  }
}

///|
fn Client::remaining(self : Client) -> BigInt {
  let now = BigInt::from_int64((self.now_ms)())
  match self.cooldowns.get(self.service) {
    Some(end) if end > now => end - now
    _ => 0N
  }
}

///|
fn retryable(status : Int32) -> Bool {
  status is (429 | 502 | 503 | 504)
}

///|
fn Client::record_cooldown(self : Client, response : Reply) -> BigInt? {
  guard retryable(response.status) &&
    response.headers.get("Retry-After") is Some(header) else {
    return None
  }
  let stamp = (self.now_ms)()
  let now = BigInt::from_int64(stamp)
  let (seconds, deadline) = if digits(header) {
    let seconds = @string.parse_bigint(header, radix=10) catch {
      _ => return None
    }
    (seconds, now + seconds * 1000)
  } else {
    let utc = stamp / 1000
    guard http_delay(header, utc) is Some(delay) else { return None }
    (BigInt::from_int64(delay), BigInt::from_int64(utc + delay) * 1000)
  }
  let expired = []
  for url, end in self.cooldowns {
    if end <= now {
      expired.push(url)
    }
  }
  for url in expired {
    self.cooldowns.remove(url)
  }
  let id = self.service
  if deadline > self.cooldowns.get(id).unwrap_or(now) {
    self.cooldowns[id] = deadline
  }
  Some(seconds)
}
