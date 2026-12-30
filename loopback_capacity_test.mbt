///|
priv struct LoopbackListenerCapacity {
  starts : Array[Int64]
  limit : Int32
  window_ms : Int64
  wait_budget_ms : Int64
}

///|
fn LoopbackListenerCapacity::LoopbackListenerCapacity(
  limit~ : Int32,
  window_ms~ : Int64,
  wait_budget_ms~ : Int64 = 240_000L,
) -> LoopbackListenerCapacity {
  { starts: [], limit, window_ms, wait_budget_ms, }
}

///|
let loopback_capacity_epoch : @bench.Timestamp = @bench.monotonic_clock_start()

///|
fn loopback_capacity_now() -> Int64 {
  (@bench.monotonic_clock_end(loopback_capacity_epoch) / 1000.0).to_int64()
}

///|
async fn LoopbackListenerCapacity::reserve(
  self : LoopbackListenerCapacity,
  count~ : Int32 = 1,
  now~ : () -> Int64 = loopback_capacity_now,
  wait~ : async (Int32) -> Unit noraise = @async.sleep,
) -> Unit {
  guard count > 0 && count <= self.limit else {
    fail("invalid loopback fixture reservation size: \{count}")
  }
  let deadline = now() + self.wait_budget_ms
  for ;; {
    let current = now()
    guard current < deadline else {
      fail("no loopback fixture capacity after \{self.wait_budget_ms} ms")
    }
    while self.starts.get(0) is Some(start) && current - start >= self.window_ms {
      ignore(self.starts.remove(0))
    }
    let needed = self.starts.length() + count - self.limit
    if needed <= 0 {
      for _ in 0..<count {
        self.starts.push(current)
      }
      return
    }
    guard self.starts.get(needed - 1) is Some(start) else {
      fail("loopback fixture capacity has no reservation to expire")
    }
    let next = start + self.window_ms
    wait((next.min(deadline) - current).to_int())
  }
}

///|
// On the observed macOS host the client and listener ephemeral pool has 16K
// ports, and TIME_WAIT can retain them for 2 × 15s; give a fixture another
// 5s to start issuing requests. The cap leaves room for tens of connections
// per fixture and for other packages using the same pool. Other platforms
// retain their original fixture behavior.
let macos_loopback_capacity : LoopbackListenerCapacity = LoopbackListenerCapacity(
  limit=300,
  window_ms=35_000L,
)

///|
async fn reserve_loopback_listeners(count~ : Int32 = 1) -> Unit {
  if @async.platform is MacOS {
    macos_loopback_capacity.reserve(count~)
  }
}

///|
async test "loopback fixture admission fails by its own budget when capacity cannot recover" {
  let capacity = LoopbackListenerCapacity(
    limit=1,
    window_ms=30L,
    wait_budget_ms=20L,
  )
  let mut clock = 100L
  let wait : async (Int32) -> Unit noraise = ms => clock += ms.to_int64()
  capacity.reserve(now=() => clock, wait~)
  try capacity.reserve(now=() => clock, wait~) catch {
    Failure(message) => assert_true(message.contains("fixture capacity"))
    error => raise error
  } noraise {
    _ => fail("admitted a fixture after its capacity wait budget")
  }
  assert_eq(clock, 120L)
}

///|
async test "loopback fixture admission reserves both timed listeners in one window" {
  let capacity = LoopbackListenerCapacity(limit=2, window_ms=30L)
  let mut clock = 100L
  let waited = []
  let wait : async (Int32) -> Unit noraise = ms => {
    waited.push(ms)
    clock += ms.to_int64()
  }
  capacity.reserve(now=() => clock, wait~)
  clock = 110L
  capacity.reserve(count=2, now=() => clock, wait~)
  assert_eq(waited, [20])
  capacity.reserve(now=() => clock, wait~)
  assert_eq(waited, [20, 30])
}

///|
async test "cancelling a full loopback fixture window never starts a bind or consumes capacity" {
  let capacity = LoopbackListenerCapacity(limit=1, window_ms=30L)
  let mut clock = 100L
  let entered = @async.Semaphore(1, initial_value=0)
  let hold = @async.Semaphore(1, initial_value=0)
  let mut binds = 0
  capacity.reserve(now=() => clock)
  // Any slot leaked by the cancelled waiter would expire at 140 ms, not 130 ms.
  clock = 110L
  @async.with_timeout(2000, () => {
    @async.with_task_group(group => {
      let pending = group.spawn(() => {
        ignore(
          bind_fresh_loopback_listener(
            () => {
              binds += 1
              ((), 50001)
            },
            _ => (),
            history=Set([]),
            before_bind=() => {
              capacity.reserve(now=() => clock, wait=_ => {
                entered.release()
                hold.acquire()
              })
            },
          ),
        )
      })
      entered.acquire()
      pending.cancel()
      let cancelled = Ok(pending.wait()) catch { error => Err(error) }
      assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
    })
  })
  assert_eq(binds, 0)
  clock = 130L
  capacity.reserve(now=() => clock, wait=ms => clock += ms.to_int64())
  assert_eq(clock, 130L, msg="cancelled reservation retained capacity")
}
