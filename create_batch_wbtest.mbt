///|
fn batch_parent_reply(id : String, key : String, deleted : Bool) -> Reply {
  let doc : Json = {
    "key": key,
    "version": 8,
    "library": { "type": "user", "id": 0 },
    "data": { "itemType": "book", "deleted": deleted },
  }
  {
    status: 200,
    headers: { "Zotero-Server-ID": id, "Last-Modified-Version": "8" },
    body: @utf8.encode(doc.stringify()),
  }
}

///|
async fn batch_submit_error(
  op : CreateBatchOperation,
  grant : Authorization,
) -> Failure {
  try op.submit(grant) catch {
    ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected error")
  }
}

///|
async test "create_batch restarts all parent preflight after either parent cooldown or retry wait" {
  for mode in ["existing cooldown", "retry wait", "repeat wait", "read failure"] {
    let id = "batch-preflight-" + mode
    let mut now = 0L
    let mut b_requests = 0
    let mut reads_active = false
    let writes = []
    let observed = []
    let base = create_fixture(id, stage => {
      if stage == "headers" {
        writes.push(stage)
      }
    })
    let client = {
      ..base,
      now_ms: () => now,
      wait: ms => {
        observed.push("wait")
        now += ms.to_int64()
      },
      send: (req, _) => {
        if req.operation == "server_info" {
          if reads_active {
            observed.push("root")
          }
          return prompt_root(id)
        }
        if req.url.has_suffix("/ABCD2345") {
          observed.push("A")
          if mode == "existing cooldown" && now == 0L {
            base.cooldowns[base.service] = 1000N
          }
          return batch_parent_reply(
            id,
            "ABCD2345",
            now > 0L && mode is ("existing cooldown" | "retry wait"),
          )
        }
        assert_true(req.url.has_suffix("/BCDE2345"))
        b_requests += 1
        observed.push("B")
        if mode != "existing cooldown" &&
          (b_requests == 1 || (b_requests == 3 && mode == "repeat wait")) {
          return { status: 503, headers: { "Retry-After": "1" }, body: b"", }
        }
        if mode == "read failure" {
          return { status: 404, headers: {}, body: b"", }
        }
        batch_parent_reply(id, "BCDE2345", false)
      },
    }
    let grant = client.authorize("Fixture")
    reads_active = true
    let drafts = [
      NewItem::note(Text("A"), parent=ItemKey::parse("ABCD2345")),
      NewItem::note(Text("B"), parent=ItemKey::parse("BCDE2345")),
    ]
    let op = client.personal_library().items().create_batch(drafts)
    let failure = batch_submit_error(op, grant)
    match mode {
      "existing cooldown" => {
        assert_eq(observed, ["root", "A", "wait", "B", "root", "A"])
        assert_true(
          failure.reason is InputError &&
          failure.item_key is Some(k) &&
          k.0 == "ABCD2345",
        )
      }
      "retry wait" => {
        assert_eq(observed, ["root", "A", "B", "wait", "B", "root", "A"])
        assert_true(
          failure.reason is InputError &&
          failure.item_key is Some(k) &&
          k.0 == "ABCD2345",
        )
      }
      "repeat wait" => {
        assert_eq(observed, [
          "root", "A", "B", "wait", "B", "root", "A", "B", "wait", "B",
        ])
        assert_true(
          failure.reason is InputError &&
          failure.item_key is None &&
          failure.operation == "items.create_batch",
        )
      }
      _ => {
        assert_eq(observed, ["root", "A", "B", "wait", "B"])
        assert_true(
          failure.reason is NotFound &&
          failure.item_key is Some(k) &&
          k.0 == "BCDE2345",
        )
      }
    }
    assert_true(op.outcomes() is None && writes.is_empty())
    assert_true(one_note(base).submit(grant) is Failed(400))
    assert_eq(writes.length(), 1)
  }
}

///|
fn two_notes(client : Client) -> CreateBatchOperation raise ClientError {
  let draft = NewItem::note(Text("body"))
  client.personal_library().items().create_batch([draft, draft])
}

///|
async test "create_batch cancellation propagates before and after dispatch and releases the same-instance gate" {
  @async.with_timeout(5000, () => {
    for at in ["root", "connect", "headers", "body", "response", "read"] {
      let reached = @async.Semaphore(1, initial_value=0)
      let mut blocked = false
      let stages = []
      let base = create_fixture("batch-cancel-" + at, stage => {
        stages.push(stage)
        if blocked && stage == at {
          reached.release()
          @async.sleep(60000)
        }
      })
      let tokens = []
      let client = {
        ..base,
        open_creation: (service, req) => {
          tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
          (base.open_creation)(service, req)
        },
      }
      let grant = client.authorize("Fixture")
      stages.clear()
      let op = two_notes(client)
      blocked = true
      @async.with_task_group() <| group => {
        let pending = group.spawn(() => op.submit(grant), allow_failure=true)
        reached.acquire()
        assert_true(batch_submit_error(op, grant).reason is InputError)
        if at is ("root" | "connect") {
          assert_true(op.outcomes() is None)
        } else {
          assert_true(
            op.outcomes().unwrap().iter().all(result => result is Unknown(_)),
          )
        }
        let count = stages.length()
        pending.cancel()
        expect_cancelled(pending)
        assert_eq(stages.length(), count)
        blocked = false
        if at is ("root" | "connect") {
          assert_true(op.outcomes() is None)
          assert_true(op.submit(grant)[0] is Failed(400))
          if at == "connect" {
            assert_true(tokens.length() == 2 && tokens[0] == tokens[1])
          }
        } else {
          guard op.outcomes() is Some([Unknown(first), Unknown(second)]) else {
            fail("lost dispatch")
          }
          for i, u in [first, second] {
            assert_true(
              u.index == i && !u.checked_complete && u.response_keys.is_empty(),
            )
            assert_eq(
              u.failure.http_status,
              if at == "read" {
                Some(200)
              } else {
                None
              },
            )
          }
          assert_true(batch_submit_error(op, grant).reason is InputError)
          assert_true(
            create_error(one_note(client), grant).reason is AuthRequired,
          )
          assert_eq(tokens.length(), 1)
          ignore(client.authorize("Gate is released"))
        }
      }
    }
  })
}

///|
async test "create_batch can retry an unsent connection error with the original token" {
  let base = create_fixture("batch-connect-error", _ => ())
  let tokens = []
  let client = {
    ..base,
    open_creation: (service, req) => {
      tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
      if tokens.length() == 1 {
        fail("OnlySynthetic")
      }
      (base.open_creation)(service, req)
    },
  }
  let op = two_notes(client)
  let grant = client.authorize("Fixture")
  let failure = batch_submit_error(op, grant)
  assert_true(
    failure.reason is Connection &&
    failure.item_key is None &&
    failure.http_status is None,
  )
  assert_true(op.outcomes() is None)
  assert_eq(tokens.length(), 1)
  assert_true(op.submit(grant)[0] is Failed(400))
  assert_true(tokens.length() == 2 && tokens[0] == tokens[1])
}

///|
async test "create_batch competes with single submit for one-use grant while queued cancellation preserves an independent grant" {
  let id = "batch-single-queue"
  let entered = @async.Semaphore(1, initial_value=0)
  let unblock = @async.Semaphore(1, initial_value=0)
  let mut starts = 0
  let active = create_fixture(id, stage => {
    if stage == "headers" {
      starts += 1
    }
    if stage == "connect" {
      entered.release()
      unblock.acquire()
    }
  })
  let other = create_fixture(id, _ => ())
  let once = active.authorize("Fixture")
  let independent = other.authorize("Independent fixture")
  let batch = two_notes(active)
  let queued_batch = two_notes(other)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let writer = group.spawn(() => one_note(active).submit(once))
      entered.acquire()
      let competing = group.spawn(() => batch_submit_error(batch, once))
      let cancelled = group.spawn(
        () => queued_batch.submit(independent),
        allow_failure=true,
      )
      @async.pause()
      cancelled.cancel()
      expect_cancelled(cancelled)
      assert_true(queued_batch.outcomes() is None)
      unblock.release()
      assert_true(writer.wait() is Failed(400))
      assert_true(
        competing.wait().reason is AuthRequired && batch.outcomes() is None,
      )
      assert_eq(starts, 1)
      assert_true(queued_batch.submit(independent)[0] is Failed(400))
    }
  })
}

///|
async test "create_batch queued preflight honors a cooldown published while waiting" {
  let id = "batch-queued-check"
  let entered = @async.Semaphore(1, initial_value=0)
  let unblock = @async.Semaphore(1, initial_value=0)
  let blocker = create_fixture(id, stage => {
    if stage == "authorize" {
      entered.release()
      unblock.acquire()
    }
  })
  let stages = []
  let base = create_fixture(id, stage => stages.push(stage))
  let client = { ..base, now_ms: () => 0L, }
  let grant = client.authorize("Fixture")
  stages.clear()
  let batch = two_notes(client)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let auth = group.spawn(() => blocker.authorize("Prompt"))
      entered.acquire()
      let waiting = group.spawn(() => batch_submit_error(batch, grant))
      @async.pause()
      client.cooldowns[client.service] = 31000N
      unblock.release()
      ignore(auth.wait())
      let cooldown = waiting.wait()
      assert_true(
        cooldown.reason is HttpError &&
        cooldown.retry_after_seconds == Some(31N),
      )
      assert_true(batch.outcomes() is None && stages.is_empty())
      client.cooldowns.clear()
      assert_true(batch.submit(grant)[0] is Failed(400))
    }
  })
}

///|
async test "create_batch keeps confirmed results and completed-page candidates when cancelled during reconciliation" {
  let id = "batch-cancel-scan"
  let reached = @async.Semaphore(1, initial_value=0)
  let base = create_fixture(id, _ => ())
  let mut pages = 0
  let client = {
    ..base,
    open_creation: (service, req) => {
      let wire = (base.open_creation)(service, req)
      {
        ..wire,
        read: () => {
          b"{\"successful\":{\"0\":{\"key\":\"ABCD2345\",\"version\":1,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>body</p>\"}}},\"success\":{\"0\":\"ABCD2345\",\"1\":\"QQQQ2345\"},\"failed\":{},\"unchanged\":{}}"
        },
      }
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
          "Total-Results": "2",
          "Last-Modified-Version": "1",
          "Zotero-Server-ID": id,
        },
        body: b"[{\"key\":\"BBBB2345\",\"version\":1,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>body</p>\"}}]",
      }
    },
  }
  let grant = client.authorize("Fixture")
  let op = two_notes(client)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let active = group.spawn(() => op.submit(grant), allow_failure=true)
      reached.acquire()
      active.cancel()
      expect_cancelled(active)
      guard op.outcomes() is Some([Created(key, version), Unknown(u)]) else {
        fail("lost partial report")
      }
      assert_true(key.0 == "ABCD2345" && version.0 == 1L && !u.checked_complete)
      assert_true(
        u.failure.reason is InvalidResponse &&
        u.failure.http_status == Some(200),
      )
      assert_eq(u.response_keys.map(k => k.0), ["QQQQ2345"])
      assert_eq(u.candidates.map(k => k.0), ["BBBB2345"])
      assert_eq(pages, 2)
      ignore(client.authorize("Gate is released"))
    }
  })
}

///|
async test "create_batch rediscovers a switched instance after the same queued wait" {
  let id = "batch-switched-during-queue"
  let entered = @async.Semaphore(1, initial_value=0)
  let unblock = @async.Semaphore(1, initial_value=0)
  let submitting = @async.Semaphore(1, initial_value=0)
  let blocker = create_fixture(id, stage => {
    if stage == "authorize" {
      entered.release()
      unblock.acquire()
    }
  })
  let mut discovered = id
  let stages = []
  let client = create_fixture(id, stage => stages.push(stage), root=() => {
    prompt_root(discovered)
  })
  let original = create_fixture(id, _ => ())
  let grant = client.authorize("Fixture")
  stages.clear()
  let batch = two_notes(client)
  @async.with_timeout(3000, () => {
    @async.with_task_group() <| group => {
      let auth = group.spawn(() => blocker.authorize("Prompt"))
      entered.acquire()
      let waiting = group.spawn(() => {
        submitting.release()
        batch_submit_error(batch, grant)
      })
      submitting.acquire()
      assert_true(stages.is_empty() && batch.outcomes() is None)
      discovered = "batch-foreign-during-queue"
      unblock.release()
      ignore(auth.wait())
      assert_true(waiting.wait().reason is InstanceChanged)
      assert_eq(stages, ["root"])
      assert_true(batch.outcomes() is None)
      assert_true(two_notes(original).submit(grant)[0] is Failed(400))
    }
  })
}
