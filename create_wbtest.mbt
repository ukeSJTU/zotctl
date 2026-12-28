///|
fn create_fixture(
  id : String,
  stage : async (String) -> Unit,
  root~ : () -> Reply = () => prompt_root(id),
  ms~ : Int32 = 3000,
  key~ : String = "OnlySynthetic",
) -> Client raise {
  {
    ..Client::new(base_url="http://127.0.0.1:1/api/", timeout_ms=ms),
    cooldowns: Map([]),
    send: (req, _) => {
      if req.operation == "server_info" {
        stage("root")
        return root()
      }
      stage("scan")
      { status: 403, headers: {}, body: b"", }
    },
    send_auth: (_, _, _) => {
      stage("authorize")
      {
        status: 200,
        headers: { "Zotero-Server-ID": id },
        body: @utf8.encode(
          ({ "key": key, "remember": false } : Json).stringify(),
        ),
      }
    },
    open_creation: (_, _) => {
      stage("connect")
      {
        start: () => stage("headers"),
        write: _ => stage("body"),
        response: () => {
          stage("response")
          {
            status: 200,
            headers: { "Zotero-Server-ID": id, "Last-Modified-Version": "8" },
            body: b"",
          }
        },
        read: () => {
          stage("read")
          b"{\"successful\":{},\"unchanged\":{},\"success\":{},\"failed\":{\"0\":{\"key\":\"\",\"message\":\"error\",\"code\":400}}}"
        },
        close: () => (),
      }
    },
  }
}

///|
fn one_note(c : Client) -> CreateOperation raise {
  c.personal_library().items().create(NewItem::note(Text("body")))
}

///|
async fn create_error(op : CreateOperation, grant : Authorization) -> Failure {
  try op.submit(grant) catch {
    ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected rejection")
  }
}

///|
async test "create op revalidates after waiting behind an authorization" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let id = "write-queue"
  let blocker = create_fixture(id, s => {
    if s == "authorize" {
      entered.release()
      release.acquire()
    }
  })
  let mut instance = id
  let stages = []
  let active = create_fixture(id, s => stages.push(s), root=() => {
    prompt_root(instance)
  })
  let grant = active.authorize("Example")
  stages.clear()
  let op = one_note(active)
  @async.with_timeout(4000, () => {
    @async.with_task_group() <| group => {
      let prompt = group.spawn(() => blocker.authorize("Prompt"))
      entered.acquire()
      let waiting = group.spawn(() => create_error(op, grant))
      @async.pause()
      instance = "changed"
      release.release()
      ignore(prompt.wait())
      assert_true(waiting.wait().reason is InstanceChanged)
      assert_true(op.outcome() is None)
      assert_eq(stages, ["root"])
      instance = id
      let restored = create_fixture(id, _ => ())
      assert_true(one_note(restored).submit(grant) is Failed(400))
    }
  })
}

///|
async test "create op cancellation preserves dispatch and releases the gate" {
  @async.with_timeout(5000, () => {
    for at in ["connect", "headers", "body", "response", "read", "scan"] {
      let reached = @async.Semaphore(1, initial_value=0)
      let mut blocked = true
      let stages = []
      let client = create_fixture("write-cancel-" + at, stage => {
        stages.push(stage)
        if blocked && stage == at {
          reached.release()
          @async.sleep(60000)
        }
        if at == "scan" && stage == "read" && blocked {
          fail("OnlySynthetic")
        }
      })
      let grant = client.authorize("Example")
      let op = one_note(client)
      @async.with_task_group() <| group => {
        let task = group.spawn(() => op.submit(grant), allow_failure=true)
        reached.acquire()
        assert_true(create_error(op, grant).reason is InputError)
        let count = stages.length()
        task.cancel()
        expect_cancelled(task)
        assert_eq(stages.length(), count)
        blocked = false
        if at == "connect" {
          assert_true(op.outcome() is None)
          assert_true(op.submit(grant) is Failed(400))
        } else {
          guard op.outcome() is Some(Unknown(u)) else { fail("lost dispatch") }
          assert_eq(
            u.failure.http_status,
            if at is ("read" | "scan") {
              Some(200)
            } else {
              None
            },
          )
          assert_true(!u.checked_complete)
          assert_true(
            create_error(one_note(client), grant).reason is AuthRequired,
          )
          assert_true(create_error(op, grant).reason is InputError)
          ignore(client.authorize("After"))
        }
      }
    }
  })
}

///|
async test "create op timeout retains token only on unsent retry" {
  for at in ["connect", "response"] {
    let mut stall = true
    let tokens = []
    let base = create_fixture(
      "write-timeout-" + at,
      stage => if stage == at && stall { @async.sleep(500) },
      ms=20,
    )
    let client = {
      ..base,
      open_creation: (service, req) => {
        tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
        (base.open_creation)(service, req)
      },
    }
    let grant = client.authorize("Example")
    let op = one_note(client)
    if at == "connect" {
      assert_true(create_error(op, grant).reason is Timeout)
      assert_true(op.outcome() is None)
      stall = false
      assert_true(op.submit(grant) is Failed(400))
      assert_true(tokens.length() == 2 && tokens[0] == tokens[1])
    } else {
      assert_true(op.submit(grant) is Unknown(u) && u.failure.reason is Timeout)
      assert_true(tokens.length() == 1)
    }
  }
}

///|
async test "create op cancellation in queue preserves grant and alias dispatches at most once" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let id = "queue-alias"
  let mut starts = 0
  let client = create_fixture(id, stage => {
    if stage == "headers" {
      starts += 1
      entered.release()
      release.acquire()
    }
  })
  let other = create_fixture(id, _ => ())
  let first = client.authorize("First")
  let second = other.authorize("Second")
  let waiting = one_note(other)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let active = group.spawn(() => one_note(client).submit(first))
      entered.acquire()
      let cancelled = group.spawn(
        () => waiting.submit(second),
        allow_failure=true,
      )
      let duplicate = group.spawn(() => create_error(one_note(client), first))
      @async.pause()
      cancelled.cancel()
      expect_cancelled(cancelled)
      assert_true(waiting.outcome() is None)
      release.release()
      assert_true(active.wait() is Failed(400))
      assert_true(duplicate.wait().reason is AuthRequired)
      assert_true(waiting.submit(second) is Failed(400))
      assert_eq(starts, 1)
    }
  })
}

///|
async test "create op does not hold submission lock during discovery cooldown" {
  let id = "preflight-delay"
  let mut busy = false
  let mut now = 0L
  let paused = @async.Semaphore(1, initial_value=0)
  let release_wait = @async.Semaphore(1, initial_value=0)
  let base = create_fixture(id, _ => (), root=() => {
    if busy {
      busy = false
      { status: 503, headers: { "Retry-After": "2" }, body: b"", }
    } else {
      prompt_root(if now > 0L { "changed" } else { id })
    }
  })
  let client = {
    ..base,
    now_ms: () => now,
    wait: ms => {
      paused.release()
      release_wait.acquire()
      now += ms.to_int64()
    },
  }
  let other = { ..create_fixture(id, _ => ()), service: "127.0.0.1:2", }
  let grant = client.authorize("First")
  busy = true
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let op = one_note(client)
      let attempt = group.spawn(() => create_error(op, grant))
      paused.acquire()
      ignore(other.authorize("Other"))
      release_wait.release()
      assert_true(attempt.wait().reason is InstanceChanged)
      assert_true(op.outcome() is None)
    }
  })
}

///|
async test "create op never forwards parent before instance check or after a stale retry" {
  let id = "expected-target"
  let mut now = 0L
  let mut reads = 0
  let mut changed = true
  let base = create_fixture(id, _ => ())
  let grant = base.authorize("Example")
  let draft = NewItem::note(Text("Draft"), parent=ItemKey::parse("ABCD2345"))
  let c = {
    ..base,
    now_ms: () => now,
    wait: ms => now += ms.to_int64(),
    send: (req, _) => {
      if req.operation == "server_info" {
        return prompt_root(if changed { "foreign" } else { id })
      }
      reads += 1
      if reads == 1 {
        changed = true
        return { status: 503, headers: { "Retry-After": "1" }, body: b"", }
      }
      {
        status: 200,
        headers: { "Last-Modified-Version": "8", "Zotero-Server-ID": id },
        body: b"{\"key\":\"ABCD2345\",\"version\":8,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"book\"}}",
      }
    },
  }
  let foreign = c.personal_library().items().create(draft)
  assert_true(create_error(foreign, grant).reason is InstanceChanged)
  assert_eq(reads, 0)
  changed = false
  let retry = { ..c, instance: None, }
  let op = retry.personal_library().items().create(draft)
  assert_true(create_error(op, grant).reason is InstanceChanged)
  assert_eq(reads, 2)
  assert_true(op.outcome() is None)
  assert_true(one_note(base).submit(grant) is Failed(400))
}

///|
async test "create op cancelled while reconciling retains response and partial candidate keys" {
  let id = "cancel-page"
  let reached = @async.Semaphore(1, initial_value=0)
  let base = create_fixture(id, _ => ())
  let mut pages = 0
  let c = {
    ..base,
    open_creation: (service, req) => {
      let wire = (base.open_creation)(service, req)
      { ..wire, read: () => b"{\"success\":{\"0\":\"QQQQ2345\"}}", }
    },
    send: (req, _) => {
      if req.operation == "server_info" {
        return prompt_root(id)
      }
      pages += 1
      if pages == 2 {
        reached.release()
        @async.sleep(60000)
      }
      {
        status: 200,
        headers: {
          "Total-Results": "3",
          "Last-Modified-Version": "1",
          "Zotero-Server-ID": id,
        },
        body: b"[{\"key\":\"BBBB2345\",\"version\":1,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>body</p>\"}}]",
      }
    },
  }
  let grant = c.authorize("Example")
  let op = one_note(c)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let active = group.spawn(() => op.submit(grant), allow_failure=true)
      reached.acquire()
      active.cancel()
      expect_cancelled(active)
      guard op.outcome() is Some(Unknown(u)) else { fail("lost result") }
      assert_false(u.checked_complete)
      assert_eq(u.response_keys.map(k => k.0), ["QQQQ2345"])
      assert_eq(u.candidates.map(k => k.0), ["BBBB2345"])
      assert_eq(pages, 2)
      ignore(c.authorize("After"))
    }
  })
}

///|
async test "create op rechecks cooldown extended while queued without spending the grant" {
  let id = "queued-delay"
  let entered = @async.Semaphore(1, initial_value=0)
  let unblock = @async.Semaphore(1, initial_value=0)
  let blocker = create_fixture(id, s => {
    if s == "authorize" {
      entered.release()
      unblock.acquire()
    }
  })
  let stages = []
  let current = { ..create_fixture(id, s => stages.push(s)), now_ms: () => 0L, }
  let grant = current.authorize("Example")
  stages.clear()
  let op = one_note(current)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let prompt = group.spawn(() => blocker.authorize("Wait"))
      entered.acquire()
      let pending = group.spawn(() => create_error(op, grant))
      @async.pause()
      current.cooldowns[current.service] = 31000N
      unblock.release()
      ignore(prompt.wait())
      assert_eq(pending.wait().retry_after_seconds, Some(31N))
      assert_true(op.outcome() is None && stages.is_empty())
      current.cooldowns.clear()
      assert_true(op.submit(grant) is Failed(400))
    }
  })
}

///|
async test "create op catches a cooldown published while connecting" {
  let deadlines = Map([])
  let base = create_fixture("late-cooldown", s => {
    if s == "connect" {
      deadlines["127.0.0.1:1"] = 31000N
    }
  })
  let c = { ..base, cooldowns: deadlines, now_ms: () => 0L, }
  let grant = c.authorize("Example")
  let op = one_note(c)
  assert_eq(create_error(op, grant).retry_after_seconds, Some(31N))
  assert_true(op.outcome() is None)
  assert_true(
    one_note(create_fixture("late-cooldown", _ => ())).submit(grant)
    is Failed(400),
  )
}

///|
async test "create op checks concurrent consumption before observing a new cooldown" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let base = create_fixture("dispatch-race", _ => ())
  let grant = base.authorize("Example")
  let slow = {
    ..base,
    send: (req, ms) => {
      entered.release()
      release.acquire()
      (base.send)(req, ms)
    },
  }
  let fast = {
    ..base,
    open_creation: (service, req) => {
      let wire = (base.open_creation)(service, req)
      {
        ..wire,
        response: () => {
          status: 429,
          headers: { "Retry-After": "61" },
          body: b"",
        },
      }
    },
  }
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let op = one_note(slow)
      let task = group.spawn(() => create_error(op, grant))
      entered.acquire()
      assert_eq(create_error(one_note(fast), grant).http_status, Some(429))
      release.release()
      assert_eq(task.wait().reason, AuthRequired)
      assert_true(op.outcome() is None)
    }
  })
}
