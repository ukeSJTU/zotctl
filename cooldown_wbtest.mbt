///|
async test "Z001 alias and fractional remaining time use the same service deadline" {
  let mut now = 900L
  let mut sends = 0
  let waits = []
  let clock_services = Map([])
  let first = {
    ..Client::new(base_url="http://localhost:080/api"),
    cooldowns: clock_services,
    now_ms: () => now,
    send: (_, _) => {
      sends += 1
      { status: 429, headers: { "Retry-After": "31" }, body: b"", }
    },
  }
  assert_eq(failure(first).http_status, Some(429))
  let second = {
    ..Client::new(base_url="http://127.0.0.1/api/"),
    cooldowns: clock_services,
    now_ms: () => now,
    wait: ms => {
      waits.push(ms)
      now += ms.to_int64()
    },
    send: (_, _) => {
      sends += 1
      fixture()
    },
  }
  now = 1100L
  assert_eq(failure(second).retry_after_seconds, Some(31N))
  now = 1900L
  assert_eq(second.server_info().api_version, 3)
  assert_eq(waits, [30000])
  assert_eq(sends, 2)
}

///|
async test "Z001 last response publishes its own delay and budgets reset on send" {
  let mut now = 0L
  let waits = []
  let mut calls = 0
  let client = {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => now,
    wait: ms => {
      waits.push(ms)
      now += ms.to_int64()
    },
    send: (_, _) => {
      calls += 1
      { status: 502, headers: { "Retry-After": "20" }, body: b"", }
    },
  }
  let f = failure(client)
  assert_eq(f.http_status, Some(502))
  assert_eq(f.retry_after_seconds, Some(20N))
  let next = { ..client, send: (_, _) => fixture(), }
  ignore(next.server_info())
  assert_eq(waits, [20000, 20000, 20000])
  assert_eq(calls, 3)
}

///|
async test "Z008 cooldown crosses both directions without exposing prompt data" {
  let mut now = 0L
  let sent = []
  let client = {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => now,
    wait: ms => now += ms.to_int64(),
    send: (_, _) => fixture(),
    send_auth: (_, _, _) => {
      sent.push(now)
      {
        status: 504,
        headers: { "Retry-After": "31", "X-Private": "Secret" },
        body: b"SecretKey",
      }
    },
  }
  for i in 0..<2 {
    try client.authorize("PrivateApplication") catch {
      ClientError(f) => {
        assert_eq(f.http_status, if i == 0 { Some(504) } else { None })
        assert_eq(f.operation, "authorize")
        assert_eq(f.retry_after_seconds, Some(31N))
      }
      e => raise e
    } noraise {
      _ => fail("expected throttle")
    }
  }
  let read = {
    ..client,
    send: (_, _) => { status: 503, headers: { "Retry-After": "7" }, body: b"", },
  }
  let f = failure(read)
  assert_eq(f.operation, "server_info")
  assert_eq(f.http_status, None)
  assert_true(f.item_key is None)
  assert_eq(f.retry_after_seconds, Some(31N))
  now = 31000
  ignore(failure(read))
  try client.authorize("Next") catch {
    ClientError(f) => assert_eq(f.http_status, Some(504))
    e => raise e
  } noraise {
    _ => fail("expected throttle")
  }
  assert_eq(sent, [0L, 52000L])
}

///|
async test "Z008 queued post rechecks cooldown without holding the instance while waiting" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let waiting = @async.Semaphore(1, initial_value=0)
  let sent = []
  let mut now = 0L
  let a = {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => now,
    send: (_, _) => prompt_root("queue-cooldown"),
    wait: _ => {
      waiting.release()
      @async.sleep(10000)
    },
    send_auth: (_, _, _) => {
      sent.push("a")
      entered.release()
      release.acquire()
      { status: 429, headers: { "Retry-After": "2" }, body: b"", }
    },
  }
  let b = {
    ..a,
    service: "127.0.0.1:22222",
    url: "http://127.0.0.1:22222/api/",
    send_auth: (_, _, _) => {
      sent.push("b")
      {
        status: 200,
        headers: { "Zotero-Server-ID": "queue-cooldown" },
        body: b"{\"key\":\"Fake\",\"remember\":true}",
      }
    },
  }
  @async.with_timeout(2000, () => {
    @async.with_task_group() <| group => {
      let first = group.spawn(() => a.authorize("A"), allow_failure=true)
      entered.acquire()
      let second = group.spawn(() => a.authorize("A2"), allow_failure=true)
      @async.pause()
      release.release()
      try first.wait() catch {
        ClientError(f) => assert_eq(f.http_status, Some(429))
        e => raise e
      } noraise {
        _ => fail("expected 429")
      }
      waiting.acquire()
      assert_true(b.authorize("B").remember)
      second.cancel()
      expect_cancelled(second)
      now = 2000
      ignore(a.server_info())
    }
  })
  assert_eq(sent, ["a", "b"])
}

///|
async test "Z001 read queued before authorization throttled is not dispatched" {
  isolated_saturation() <| () => {
    let mut calls = 0
    let client = {
      ..Client::new(),
      cooldowns: Map([]),
      now_ms: () => 0L,
      send: (_, _) => {
        calls += 1
        prompt_root("read-cooldown")
      },
      send_auth: (_, _, _) => {
        status: 429,
        headers: { "Retry-After": "999999999999999999999" },
        body: b"",
      },
    }
    ignore(client.server_info())
    @async.with_timeout(3000, () => {
      @async.with_task_group() <| group => {
        saturated(() => {
          group.spawn_bg(() => {
            assert_eq(
              failure(client).retry_after_seconds,
              Some(999999999999999999999N),
            )
          })
          @async.pause()
          try client.authorize("Test") catch {
            ClientError(f) => assert_eq(f.http_status, Some(429))
            e => raise e
          } noraise {
            _ => fail("expected failure")
          }
        })
      }
    })
    assert_eq(calls, 1)
  }
}

///|
async test "Z001 overlapping responses use the latest deadline and a per-dispatch budget" {
  for extra in [0, 10, 11] {
    let started = @async.Semaphore(1, initial_value=0)
    let respond = @async.Semaphore(1, initial_value=0)
    let extended = @async.Semaphore(1, initial_value=0)
    let mut now = 0L
    let mut attempts = 0
    let first = {
      ..Client::new(),
      cooldowns: Map([]),
      now_ms: () => now,
      send: (_, _) => {
        attempts += 1
        if attempts == 1 {
          return { status: 503, headers: { "Retry-After": "20" }, body: b"", }
        }
        fixture()
      },
      wait: ms => {
        if now == 0 {
          respond.release()
          extended.acquire()
        }
        now += ms.to_int64()
      },
    }
    let other = {
      ..first,
      send: (_, _) => prompt_root("extension"),
      send_auth: (_, _, _) => {
        started.release()
        respond.acquire()
        let delay = if extra == 0 { "5" } else { (20 + extra).to_string() }
        { status: 429, headers: { "Retry-After": delay }, body: b"", }
      },
    }
    @async.with_timeout(3000, () => {
      @async.with_task_group() <| group => {
        group.spawn_bg(() => {
          try other.authorize("B") catch {
            ClientError(f) =>
              assert_eq(
                f.retry_after_seconds,
                Some(if extra == 0 { 5N } else { BigInt::from_int(20 + extra) }),
              )
            e => raise e
          } noraise {
            _ => fail("expected limit")
          }
          extended.release()
        })
        started.acquire()
        if extra == 11 {
          let f = failure(first)
          assert_eq(f.http_status, Some(503))
          assert_eq(f.retry_after_seconds, Some(11N))
          assert_eq(attempts, 1)
        } else {
          ignore(first.server_info())
          assert_eq(now, (20 + extra).to_int64() * 1000)
          assert_eq(attempts, 2)
        }
      }
    })
  }
}

///|
async test "Z001 obsolete HTTP dates use UTC and the rolling fifty year boundary" {
  for
    (header, start, delay) in [
      ("Sunday, 06-Nov-94 08:49:37 GMT", 784111767000L, 10000),
      ("Sun Nov  6 08:49:37 1994", 784111767000L, 10000),
      ("Wed Nov 16 00:00:00 1994", 784943990000L, 10000),
      ("Sunday, 01-Jan-50 00:00:01 GMT", 946684800000L, 0),
      ("Saturday, 01-Jan-50 00:00:01 GMT", 946684800000L, 500),
      ("Fri Nov  6 08:49:37 1994", 784111767000L, 500),
      ("Sun Nov 6 08:49:37 1994", 784111767000L, 500),
      ("Sunday, 31-Feb-94 08:49:37 GMT", 784111767000L, 500),
    ] {
    let waits = []
    let client = retry_fixture(503, header, waits, start~)
    ignore(client.server_info())
    assert_eq(waits, [delay])
  }
  let waits = []
  let client = retry_fixture(
    429,
    "Saturday, 01-Jan-50 00:00:00 GMT",
    waits,
    start=946684800000L,
  )
  assert_eq(failure(client).retry_after_seconds, Some(1577923200N))
}

///|
async test "Z001 absolute date deadline does not inherit receipt milliseconds" {
  let mut now = 784111746900L
  let first = {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => now,
    send: (_, _) => {
      status: 503,
      headers: { "Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT" },
      body: b"",
    },
  }
  assert_eq(failure(first).retry_after_seconds, Some(31N))
  now = 784111747000L
  let next = {
    ..first,
    wait: ms => now += ms.to_int64(),
    send: (_, _) => fixture(),
  }
  ignore(next.server_info())
  assert_eq(now, 784111777000L)
}

///|
async test "Z001 leap day before March first is inside the fifty year window" {
  let client = retry_fixture(
    429,
    "Saturday, 29-Feb-48 12:00:00 GMT",
    [],
    start=888710400000L,
  )
  assert_eq(failure(client).retry_after_seconds, Some(1577880000N))
}

///|
async test "Z037 exhausted item reads keep the requested key" {
  let client = {
    ..Client::new(),
    cooldowns: Map([]),
    wait: _ => (),
    send: (req, _) => {
      if req.url.has_suffix("/api/") {
        fixture()
      } else {
        { status: 503, headers: {}, body: b"", }
      }
    },
  }
  try client.personal_library().items().get(ItemKey::parse("ABCD2345")) catch {
    ClientError(f) => {
      assert_eq(f.http_status, Some(503))
      assert_true(f.item_key is Some(k) && k.0 == "ABCD2345")
    }
    e => raise e
  } noraise {
    _ => fail("expected busy")
  }
}

///|
async test "Z001 bound root keeps non-retryable response classifications" {
  let original = { ..Client::new(), send: (_, _) => fixture(), }
  ignore(original.server_info())
  for
    (status, reason) in [
      (401, Reason::AuthRequired),
      (403, ApiDisabled),
      (200, InvalidResponse),
    ] {
    let next = {
      ..original,
      send: (_, _) => {
        let reply = fixture()
        reply.headers["Zotero-Server-ID"] = if status == 200 {
          ""
        } else {
          "other"
        }
        { ..reply, status, }
      },
    }
    assert_eq(failure(next).reason, reason)
  }
}
