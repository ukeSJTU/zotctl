///|
fn prompt_root(id : String) -> Reply {
  let root = fixture()
  root.headers["Zotero-Server-ID"] = id
  root
}

///|
async fn expect_cancelled(task : @async.Task[Authorization]) -> Unit {
  try task.wait() catch {
    @async.WaitedTaskAlreadyCancelled => ()
    e => raise e
  } noraise {
    _ => fail("expected external cancellation")
  }
}

///|
async test "Z008 separate prompt timeout and no retry after transport failure" {
  for timeout in [false, true] {
    let attempts = []
    let client = {
      ..Client::new(timeout_ms=17),
      send: (_, ms) => {
        attempts.push(ms)
        prompt_root("auth-timeout")
      },
      send_auth: (_, _, ms) => {
        attempts.push(ms)
        if timeout {
          @async.with_timeout(1, () => @async.sleep(500))
        }
        fail("sensitive transport failure")
      },
    }
    try client.authorize("Test") catch {
      ClientError(f) => {
        assert_eq(f.reason, if timeout { Timeout } else { Connection })
        assert_eq(f.operation, "authorize")
        assert_eq(f.http_status, None)
      }
      e => raise e
    } noraise {
      _ => fail("unexpected success")
    }
    assert_eq(attempts, [17, 120000])
  }
}

///|
async test "Z008 same instance serializes clients and cancellation never sends a queued prompt" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let sent = []
  fn client(label : String) -> Client raise {
    {
      ..Client::new(),
      send: (_, _) => prompt_root("auth-queue"),
      send_auth: (_, _, _) => {
        sent.push(label)
        if label == "first" {
          entered.release()
          release.acquire()
          fail("transport error")
        }
        {
          status: 200,
          headers: { "Zotero-Server-ID": "auth-queue" },
          body: b"{\"key\":\"SyntheticOnly\",\"remember\":false}",
        }
      },
    }
  }
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      group.spawn_bg(() => {
        try client("first").authorize("First") catch {
          ClientError(f) => assert_true(f.reason is Connection)
          e => raise e
        } noraise {
          _ => fail("expected failure")
        }
      })
      entered.acquire()
      let cancelled = group.spawn(
        () => client("cancelled").authorize("B"),
        allow_failure=true,
      )
      let last = group.spawn(() => client("last").authorize("C"))
      @async.pause()
      assert_eq(sent, ["first"])
      cancelled.cancel()
      expect_cancelled(cancelled)
      release.release()
      assert_false(last.wait().remember)
    }
  })
  assert_eq(sent, ["first", "last"])
}

///|
async test "Z008 cancelled active prompt releases the instance and HTTP date does not retry" {
  let entered = @async.Semaphore(1, initial_value=0)
  let mut calls = 0
  let client = {
    ..Client::new(),
    cooldowns: Map([]),
    now_ms: () => 784111767000L,
    send: (_, _) => prompt_root("auth-active"),
    send_auth: (_, _, _) => {
      calls += 1
      if calls == 1 {
        entered.release()
        @async.sleep(10000)
      }
      {
        status: 429,
        headers: { "Retry-After": "Sun, 06 Nov 1994 08:49:37 GMT" },
        body: b"",
      }
    },
  }
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let active = group.spawn(
        () => client.authorize("First"),
        allow_failure=true,
      )
      entered.acquire()
      active.cancel()
      expect_cancelled(active)
      try client.authorize("Next") catch {
        ClientError(f) => {
          assert_eq(f.http_status, Some(429))
          assert_eq(f.retry_after_seconds, Some(10N))
        }
        e => raise e
      } noraise {
        _ => fail("expected throttling")
      }
    }
  })
  assert_eq(calls, 2)
}
