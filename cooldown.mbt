///|
let deadlines : Map[String, BigInt] = Map([])

///|
// Store only the expiry of the disclosure restriction, never the grant.
let private_cooldown_deadlines : Map[String, BigInt] = Map([])

///|
// Authorization callbacks may discover the service through another client.
// Scope the privacy rule to the service and callback lifetime, not its instance.
let authorization_cooldown_scopes : Map[String, Int32] = Map([])

///|
async fn[T] Client::with_private_authorization_cooldown(
  self : Client,
  acquire : async () -> T,
) -> T {
  let service = self.service
  authorization_cooldown_scopes[service] = authorization_cooldown_scopes
    .get(service)
    .unwrap_or(0) +
    1
  defer {
    let count = authorization_cooldown_scopes[service]
    if count == 1 {
      authorization_cooldown_scopes.remove(service)
    } else {
      authorization_cooldown_scopes[service] = count - 1
    }
  }
  acquire()
}

///|
fn Client::with_cooldown_privacy(
  self : Client,
  hide : (BigInt) -> Bool,
) -> Client {
  {
    ..self,
    cooldown_privacy: seconds => {
      (self.cooldown_privacy)(seconds) || hide(seconds)
    },
  }
}

///|
fn Client::hides_cooldown(
  self : Client,
  seconds : BigInt,
  extra : ((BigInt) -> Bool)?,
) -> Bool {
  authorization_cooldown_scopes.contains(self.service) ||
  (self.cooldown_privacy)(seconds) ||
  (extra is Some(hide) && hide(seconds))
}

///|
// The attempt returns None if a response extended the cooldown while
// acquiring a read slot or submission lock. Wait outside both gates.
async fn[T] Client::dispatch(
  self : Client,
  req : Request,
  status : Int32?,
  attempt : async () -> T?,
  before? : async () -> Unit,
  hide_delay? : (BigInt) -> Bool,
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
      let seconds = (ms + 999) / 1000
      let delay = if self.hides_cooldown(seconds, hide_delay) {
        if self.cooldowns.get(self.service) is Some(deadline) {
          private_cooldown_deadlines[self.service] = deadline
        }
        None
      } else {
        self.public_cooldown_delay(Some(seconds))
      }
      raise diagnostic(HttpError, status?, delay?, operation=req.operation)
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
fn Client::record_cooldown(
  self : Client,
  response : Reply,
  hide_delay? : (BigInt) -> Bool,
) -> BigInt? {
  let seconds = self.observe_cooldown(response, hide_delay?)
  self.public_cooldown_delay(seconds, hide_delay?)
}

///|
fn Client::public_cooldown_delay(
  self : Client,
  seconds : BigInt?,
  hide_delay? : (BigInt) -> Bool,
) -> BigInt? {
  guard seconds is Some(delay) else { return None }
  if self.hides_cooldown(delay, hide_delay) ||
    (
      private_cooldown_deadlines.get(self.service) is Some(end) &&
      end > BigInt::from_int64((self.now_ms)())
    ) {
    None
  } else {
    seconds
  }
}

///|
fn Client::observe_cooldown(
  self : Client,
  response : Reply,
  hide_delay? : (BigInt) -> Bool,
) -> BigInt? {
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
    guard @httpdate.retry_after_seconds(header, utc) is Some(delay) else {
      return None
    }
    (BigInt::from_int64(delay), BigInt::from_int64(utc + delay) * 1000)
  }
  let id = self.service
  drop_expired_cooldowns(self.cooldowns, now)
  drop_expired_cooldowns(private_cooldown_deadlines, now)
  let current = self.cooldowns.get(id).unwrap_or(now)
  let active_until = if current > deadline { current } else { deadline }
  if active_until > current {
    self.cooldowns[id] = active_until
  }
  if active_until > now &&
    (
      private_cooldown_deadlines.contains(id) ||
      self.hides_cooldown(seconds, hide_delay)
    ) {
    private_cooldown_deadlines[id] = active_until
  }
  Some(seconds)
}

///|
fn drop_expired_cooldowns(records : Map[String, BigInt], now : BigInt) -> Unit {
  let expired = []
  for url, end in records {
    if end <= now {
      expired.push(url)
    }
  }
  for url in expired {
    records.remove(url)
  }
}
