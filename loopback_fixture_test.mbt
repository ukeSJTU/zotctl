///|
const MIN_LOOPBACK_BIND_ATTEMPTS = 32

///|
// SDK cooldowns outlive fixtures, so keep a port reserved even after close.
let loopback_fixture_ports : Set[UInt16] = Set([])

///|
fn assert_registered_loopback_fixture(addr : @socket.Addr) -> Unit raise {
  assert_true(
    loopback_fixture_ports.contains(addr.port),
    msg="loopback fixture port \{addr.port} was not registered",
  )
}

///|
async fn[T] bind_fresh_loopback_listener(
  bind : async () -> (T, UInt16),
  close : (T) -> Unit,
  history~ : Set[UInt16] = loopback_fixture_ports,
  before_bind~ : async () -> Unit = () => (),
) -> T {
  before_bind()
  // A sequential port scan can encounter every recorded port before a fresh one.
  // Snapshot the budget so concurrent allocations cannot extend this retry loop.
  let attempts = (history.length() + 1).max(MIN_LOOPBACK_BIND_ATTEMPTS)
  for _ in 0..<attempts {
    let (listener, port) = bind()
    // No suspension between checking and reserving a port.
    if history.insert_and_check(port) {
      break listener
    }
    close(listener)
  } nobreak {
    fail("no fresh loopback fixture port after \{attempts} attempts")
  }
}

///|
async fn listen_loopback_http() -> @http.Server {
  reserve_loopback_listeners()
  listen_reserved_loopback_http()
}

///|
// A timed multi-listener scenario reserves all slots before starting its clock.
async fn listen_reserved_loopback_http() -> @http.Server {
  bind_fresh_loopback_listener(
    () => {
      let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
      (server, server.local_addr().port)
    },
    @http.Server::close,
  )
}

///|
async fn listen_loopback_tcp() -> @socket.TcpServer {
  bind_fresh_loopback_listener(
    () => {
      let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      (server, server.local_addr().port)
    },
    @socket.TcpServer::close,
    before_bind=() => reserve_loopback_listeners(),
  )
}

///|
async test "loopback fixtures reject a TCP candidate on a previously used HTTP port" {
  let old = listen_loopback_http()
  let old_port = old.local_addr().port
  old.close()
  let mut attempts = 0
  let first_candidate = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer first_candidate.close()
  let fresh = bind_fresh_loopback_listener(
    () => {
      attempts += 1
      // Simulate the OS returning the old HTTP port, without relying on reuse.
      if attempts == 1 {
        return (first_candidate, old_port)
      }
      let candidate = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      (candidate, candidate.local_addr().port)
    },
    @socket.TcpServer::close,
  )
  defer fresh.close()
  assert_true(attempts > 1)
  assert_true(fresh.local_addr().port != old_port)
}

///|
async test "loopback fixtures close a rejected listener before binding again" {
  let old = listen_loopback_http()
  let old_port = old.local_addr().port
  old.close()
  let duplicate = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer duplicate.close()
  let mut offered_duplicate = false
  let mut discarded = 0
  let fresh = bind_fresh_loopback_listener(
    () => {
      if !offered_duplicate {
        offered_duplicate = true
        return (duplicate, old_port)
      }
      assert_true(discarded > 0)
      let next = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
      (next, next.local_addr().port)
    },
    candidate => {
      candidate.close()
      discarded += 1
    },
  )
  defer fresh.close()
}

///|
async test "loopback fixtures find a fresh port after a long run of distinct used ports" {
  let used = Array::makei(64, i => (50000 + i).to_uint16())
  let candidates = used.copy()
  candidates.push(50064)
  let history = Set(used)
  let discarded = []
  let mut attempts = 0
  let fresh = bind_fresh_loopback_listener(
    () => {
      guard candidates.get(attempts) is Some(port) else {
        fail("bound again after the fresh candidate")
      }
      attempts += 1
      (port, port)
    },
    port => discarded.push(port),
    history~,
  )
  assert_eq(fresh, 50064)
  assert_eq(attempts, 65)
  assert_eq(discarded, used)
}

///|
async test "loopback fixtures wait for a full window before trying dynamic ports" {
  let capacity = LoopbackListenerCapacity(limit=1, window_ms=30L)
  let mut clock = 100L
  let slept = []
  let wait : async (Int32) -> Unit noraise = ms => {
    slept.push(ms)
    clock += ms.to_int64()
  }
  capacity.reserve(now=() => clock, wait~)
  clock = 110L
  let used : UInt16 = 50000
  let fresh : UInt16 = 50001
  let history = Set([used])
  let mut attempts = 0
  let port = bind_fresh_loopback_listener(
    () => {
      attempts += 1
      let port = if clock < 130L { used } else { fresh }
      (port, port)
    },
    _ => (),
    history~,
    before_bind=() => capacity.reserve(now=() => clock, wait~),
  )
  assert_eq(slept, [20])
  assert_eq(attempts, 1)
  assert_eq(port, fresh)
  assert_true(history.contains(port))
}

///|
async test "shared loopback TCP fixture records its port and exchanges bytes" {
  let server = listen_loopback_tcp()
  defer server.close()
  let addr = server.local_addr()
  assert_registered_loopback_fixture(addr)
  @async.with_timeout(2000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        let connection = server.accept()
        defer connection.close()
        connection.write(b"ready")
      })
      let client = @socket.Tcp::connect(addr)
      defer client.close()
      assert_eq(client.read_exactly(5), b"ready")
    })
  })
}

///|
async test "loopback fixtures fail clearly after exhausting duplicate candidates" {
  let old_port : UInt16 = 50000
  let history = Set([old_port])
  let mut attempts = 0
  let mut discarded = 0
  try
    bind_fresh_loopback_listener(
      () => {
        attempts += 1
        if attempts > 32 {
          fail("repeated bind beyond the fixture retry budget")
        }
        ((), old_port)
      },
      _ => discarded += 1,
      history~,
    )
  catch {
    Failure(message) =>
      assert_true(
        message.contains("no fresh loopback fixture port after 32 attempts"),
      )
    error => raise error
  } noraise {
    _ => fail("expected the fixture retry budget to be exhausted")
  }
  assert_eq(attempts, 32)
  assert_eq(discarded, attempts)
}

///|
async test "loopback fixtures propagate bind failures without retrying" {
  let mut attempts = 0
  try
    bind_fresh_loopback_listener(
      () => {
        attempts += 1
        fail("synthetic listener bind failure")
      },
      (_ : Unit) => (),
    )
  catch {
    Failure(message) =>
      assert_true(message.contains("synthetic listener bind failure"))
    error => raise error
  } noraise {
    _ => fail("expected a bind failure")
  }
  assert_eq(attempts, 1)
}
