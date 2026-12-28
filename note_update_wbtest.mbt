///|
fn update_fixture(
  id : String,
  stage : async (String) -> Unit,
  version~ : () -> Int64 = () => 7L,
  read_report~ : async () -> Bytes = () => {
    b"{\"successful\":{},\"success\":{},\"unchanged\":{\"0\":\"ABCD2345\"},\"failed\":{}}"
  },
  remember~ : Bool = false,
  ms~ : Int32 = 3000,
) -> Client raise {
  let base = create_fixture(id, stage, ms~)
  {
    ..base,
    send: (request, _) => {
      if request.url == base.url {
        stage("root")
        return prompt_root(id)
      }
      assert_eq(request.url, base.url + "users/0/items/ABCD2345")
      let v = version().to_string()
      stage("detail")
      {
        status: 200,
        headers: { "Zotero-Server-ID": id, "Last-Modified-Version": v },
        body: @utf8.encode(
          "{\"key\":\"ABCD2345\",\"version\":\{v},\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"BeforeMarker\"}}",
        ),
      }
    },
    send_auth: (req, payload, timeout) => {
      let reply = (base.send_auth)(req, payload, timeout)
      if remember {
        { ..reply, body: b"{\"key\":\"OnlySynthetic\",\"remember\":true}", }
      } else {
        reply
      }
    },
    open_creation: (service, req) => {
      let wire = (base.open_creation)(service, req)
      {
        ..wire,
        read: () => {
          stage("read")
          read_report()
        },
      }
    },
  }
}

///|
async fn update_operation(client : Client) -> NoteUpdateOperation {
  let notes = client.personal_library().notes()
  notes.update(
    notes.preview_update(ItemKey::parse("ABCD2345"), Html("AfterMarker")),
  )
}

///|
async fn update_error(
  op : NoteUpdateOperation,
  grant : Authorization,
) -> Failure {
  try op.submit(grant) catch {
    ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected a note update error")
  }
}

///|
async test "notes.update discards a pre-read overtaken by authorization and rechecks after queued cooldown" {
  let id = "update-gate-fixture"
  let entered_detail = @async.Semaphore(1, initial_value=0)
  let entered_auth = @async.Semaphore(1, initial_value=0)
  let release_auth = @async.Semaphore(1, initial_value=0)
  let release_detail = @async.Semaphore(1, initial_value=0)
  let left_detail = @async.Semaphore(1, initial_value=0)
  let stages = []
  let mut stall_read = false
  let mut current_version = 7L
  let mut now = 0L
  let base = update_fixture(
    id,
    stage => {
      stages.push(stage)
      if stall_read && stage == "detail" {
        stall_read = false
        entered_detail.release()
        release_detail.acquire()
        left_detail.release()
      }
    },
    version=() => current_version,
  )
  let target = {
    ..base,
    now_ms: () => now,
    wait: ms => {
      stages.push("wait")
      now += ms.to_int64()
      current_version = 8L
    },
  }
  let blocker = create_fixture(id, stage => {
    if stage == "authorize" {
      entered_auth.release()
      release_auth.acquire()
    }
  })
  let grant = target.authorize("Fixture")
  let op = update_operation(target)
  stages.clear()
  stall_read = true
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let attempt = group.spawn(() => op.submit(grant))
      entered_detail.acquire()
      let prompt = group.spawn(() => blocker.authorize("Queued prompt"))
      entered_auth.acquire() // The detail read does not hold the write gate.
      release_detail.release()
      left_detail.acquire()
      @async.pause()
      assert_true(op.outcome() is None)
      assert_true(update_error(op, grant).reason is InputError)
      target.cooldowns[target.service] = 1000N
      release_auth.release()
      ignore(prompt.wait())
      assert_true(
        attempt.wait()
        is VersionConflict(Current({ version: ObjectVersion(8L), .. })),
      )
    }
  })
  assert_eq(stages, ["root", "detail", "wait", "root", "detail"])
  assert_true(update_operation(target).submit(grant) is Unchanged)
}

///|
async test "notes.update leaves the gate on cooldown discovered while connecting and starts from the root" {
  let id = "update-connect-cooldown"
  let deadlines = Map([])
  let mut late = true
  let mut now = 0L
  let mut v = 7L
  let stages = []
  let base = update_fixture(
    id,
    stage => {
      stages.push(stage)
      if late && stage == "connect" {
        late = false
        deadlines["127.0.0.1:1"] = 1000N
      }
    },
    version=() => v,
  )
  let target = {
    ..base,
    cooldowns: deadlines,
    now_ms: () => now,
    wait: ms => {
      stages.push("wait")
      now += ms.to_int64()
      v = 8L
    },
  }
  let grant = target.authorize("Fixture")
  let operation = update_operation(target)
  stages.clear()
  assert_true(
    operation.submit(grant)
    is VersionConflict(Current({ version: ObjectVersion(8L), .. })),
  )
  assert_eq(stages, ["root", "detail", "connect", "wait", "root", "detail"])
  assert_true(update_operation(target).submit(grant) is Unchanged)
}

///|
async test "notes.update consumes one-shot aliases serially and accepts a remembered grant for distinct operations" {
  for remember in [false, true] {
    let id = if remember {
      "update-remembered-fixture"
    } else {
      "update-one-shot-fixture"
    }
    let entered = @async.Semaphore(1, initial_value=0)
    let release = @async.Semaphore(1, initial_value=0)
    let mut writes = 0
    let client = update_fixture(
      id,
      stage => {
        if stage == "headers" {
          writes += 1
          if writes == 1 {
            entered.release()
            release.acquire()
          }
        }
      },
      remember~,
    )
    let grant = client.authorize("Fixture")
    let alias_grant = grant
    let first = update_operation(client)
    let second = update_operation(client)
    @async.with_timeout(3000, () => {
      @async.with_task_group() <| group => {
        let active = group.spawn(() => first.submit(grant))
        entered.acquire()
        let pending = group.spawn(() => {
          Ok(second.submit(alias_grant)) catch {
            e => Err(e)
          }
        })
        @async.pause()
        assert_eq(writes, 1)
        release.release()
        assert_true(active.wait() is Unchanged)
        if remember {
          assert_true(pending.wait() is Ok(Unchanged))
        } else {
          assert_true(
            pending.wait() is Err(ClientError({ reason: AuthRequired, .. })),
          )
          assert_true(second.outcome() is None)
        }
      }
    })
    assert_eq(writes, if remember { 2 } else { 1 })
  }
}

///|
async test "notes.update cancellation distinguishes unsent, possibly dispatched and conflict checks" {
  for
    at in [
      "connect", "headers", "body", "response", "read", "unknown-check", "conflict-check",
    ] {
    let id = "update-cancel-" + at
    let reached = @async.Semaphore(1, initial_value=0)
    let mut posted = false
    let mut block = true
    let stages = []
    let client = update_fixture(
      id,
      stage => {
        stages.push(stage)
        if stage == "headers" {
          posted = true
        }
        if block &&
          (
            stage == at ||
            (posted && stage == "detail" && at.has_suffix("-check"))
          ) {
          reached.release()
          @async.sleep(60000)
        }
      },
      read_report=() => {
        match at {
          "unknown-check" => b"malformed"
          "conflict-check" =>
            b"{\"successful\":{},\"success\":{},\"unchanged\":{},\"failed\":{\"0\":{\"key\":\"ABCD2345\",\"code\":412,\"message\":\"ServiceMarker\"}}}"
          _ =>
            b"{\"successful\":{},\"success\":{},\"unchanged\":{\"0\":\"ABCD2345\"},\"failed\":{}}"
        }
      },
    )
    let op = update_operation(client)
    let grant = client.authorize("Fixture")
    @async.with_timeout(3000, () => {
      @async.with_task_group() <| group => {
        let task = group.spawn(() => op.submit(grant), allow_failure=true)
        reached.acquire()
        assert_true(update_error(op, grant).reason is InputError)
        if at == "connect" {
          assert_true(op.outcome() is None)
        }
        let count = stages.length()
        task.cancel()
        expect_cancelled(task)
        assert_eq(stages.length(), count)
      }
    })
    block = false
    match at {
      "connect" => {
        assert_true(op.outcome() is None)
        assert_true(op.submit(grant) is Unchanged)
      }
      "conflict-check" =>
        assert_true(op.outcome() is Some(VersionConflict(NotChecked)))
      _ => {
        guard op.outcome() is Some(Unknown(info)) else {
          fail("lost dispatch evidence")
        }
        assert_true(info.check is NotChecked)
        if at == "unknown-check" {
          assert_true(info.failure.reason is InvalidResponse)
          assert_eq(info.failure.http_status, Some(200))
        } else {
          assert_true(info.failure.reason is Connection)
          assert_eq(
            info.failure.http_status,
            if at == "read" {
              Some(200)
            } else {
              None
            },
          )
        }
      }
    }
    if at != "connect" {
      let candidate = update_operation(client)
      let count = stages.length()
      assert_true(update_error(candidate, grant).reason is AuthRequired)
      assert_true(update_error(op, grant).reason is InputError)
      assert_eq(stages.length(), count)
      ignore(client.authorize("Gate released"))
    }
  }
}

///|
async test "notes.update preserves pre-dispatch connection errors and reconciles dispatch timeouts without replay" {
  for at in ["connect", "connect-timeout", "write-timeout", "read"] {
    let id = "update-transport-" + at
    let mut stuck = true
    let stages = []
    let client = update_fixture(
      id,
      stage => {
        stages.push(stage)
        if stuck &&
          (
            (at == "write-timeout" && stage == "response") ||
            (at == "connect-timeout" && stage == "connect") ||
            at == stage
          ) {
          if at.has_suffix("-timeout") {
            @async.sleep(500)
          }
          fail("ExternalExceptionMarker")
        }
      },
      ms=20,
    )
    let grant = client.authorize("Fixture")
    let op = update_operation(client)
    stages.clear()
    if at.has_prefix("connect") {
      let failure = update_error(op, grant)
      assert_true(
        (at, failure.reason)
        is (("connect", Connection) | ("connect-timeout", Timeout)),
      )
      assert_false("\{Repr(failure)}".contains("ExternalExceptionMarker"))
      assert_true(op.outcome() is None)
      assert_eq(stages, ["root", "detail", "connect"])
      stuck = false
      assert_true(op.submit(grant) is Unchanged)
    } else {
      guard op.submit(grant) is Unknown(info) && info.check is Current(c) else {
        fail("expected unconfirmed result with read-back")
      }
      assert_true(c.matches_before && !c.matches_after)
      assert_true(
        (at, info.failure.reason)
        is (("read", Connection) | ("write-timeout", Timeout)),
      )
      assert_eq(
        info.failure.http_status,
        if at == "read" {
          Some(200)
        } else {
          None
        },
      )
      assert_false("\{Repr(info.failure)}".contains("ExternalExceptionMarker"))
      assert_eq(stages.filter(s => s == "headers").length(), 1)
      assert_eq(stages.filter(s => s == "root").length(), 2)
    }
  }
}

///|
async test "notes.update cancellation while queued neither reads nor consumes the grant" {
  let id = "update-cancel-queued"
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let blocker = create_fixture(id, s => {
    if s == "authorize" {
      entered.release()
      release.acquire()
    }
  })
  let stages = []
  let client = update_fixture(id, s => stages.push(s))
  let grant = client.authorize("Fixture")
  let op = update_operation(client)
  stages.clear()
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let active = group.spawn(() => blocker.authorize("Hold gate"))
      entered.acquire()
      let pending = group.spawn(() => op.submit(grant), allow_failure=true)
      @async.pause()
      assert_true(op.outcome() is None)
      pending.cancel()
      expect_cancelled(pending)
      assert_true(stages.is_empty())
      release.release()
      ignore(active.wait())
    }
  })
  assert_true(op.submit(grant) is Unchanged)
}

///|
async test "notes.update retries failed GETs only and leaves unreadable recovery evidence unset" {
  for
    mode in [
      "preflight-detail-retry", "discovery-failure", "check-gone", "check-failure",
      "check-retry",
    ] {
    let id = "update-read-" + mode
    let mut staged = false
    let mut posted = false
    let mut retried = false
    let trace = []
    let base = update_fixture(
      id,
      stage => {
        if stage == "headers" {
          posted = true
        }
        if staged {
          trace.push(stage)
        }
      },
      read_report=() => b"invalid reply",
    )
    let client = {
      ..base,
      wait: _ => (),
      send: (req, ms) => {
        if staged && req.url == base.url {
          if mode == "discovery-failure" || (posted && mode == "check-failure") {
            trace.push("root")
            return { status: 403, headers: {}, body: b"ServiceMarker", }
          }
          if posted && mode == "check-gone" {
            trace.push("root")
            return prompt_root("different-database")
          }
        }
        if staged &&
          req.url != base.url &&
          !retried &&
          (
            mode == "preflight-detail-retry" ||
            (posted && mode == "check-retry")
          ) {
          retried = true
          trace.push("detail")
          return {
            status: 503,
            headers: { "Retry-After": "0" },
            body: b"ServiceMarker",
          }
        }
        (base.send)(req, ms)
      },
    }
    let grant = client.authorize("Fixture")
    let op = update_operation(client)
    staged = true
    if mode == "discovery-failure" {
      let f = update_error(op, grant)
      assert_true(f.reason is ApiDisabled)
      assert_eq(f.operation, "server_info")
      assert_true(op.outcome() is None)
      assert_eq(trace, ["root"])
      staged = false
      assert_true(op.submit(grant) is Unknown(_))
    } else {
      guard op.submit(grant) is Unknown(info) else {
        fail("unreadable report was trusted")
      }
      assert_true(info.failure.reason is InvalidResponse)
      assert_eq(info.failure.http_status, Some(200))
      assert_eq(trace.filter(s => s == "headers"), ["headers"])
      let requests = trace.filter(s => s is ("root" | "detail" | "headers"))
      match mode {
        "preflight-detail-retry" => {
          assert_true(info.check is Current(_))
          assert_eq(requests, [
            "root", "detail", "detail", "headers", "root", "detail",
          ])
        }
        "check-retry" => {
          assert_true(info.check is Current(_))
          assert_eq(requests, [
            "root", "detail", "headers", "root", "detail", "detail",
          ])
        }
        _ => {
          assert_true(info.check is NotChecked)
          assert_eq(requests, ["root", "detail", "headers", "root"])
        }
      }
    }
  }
}
