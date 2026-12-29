///|
async test "group create_batch rechecks every parent after the later parent waits for retry" {
  let instance = "group-batch-retry"
  let target = "http://127.0.0.1:1/api/groups/7/items"
  let mut now = 0L
  let mut reads_active = false
  let trace = []
  let base = create_fixture(instance, stage => trace.push(stage))
  let client = {
    ..base,
    now_ms: () => now,
    wait: ms => {
      trace.push("wait")
      now += ms.to_int64()
    },
    send: (req, _) => {
      if req.operation == "server_info" {
        if reads_active {
          trace.push("root")
        }
        return prompt_root(instance)
      }
      let (key, deleted) = if req.url == target + "/ABCD2345" {
        trace.push("A")
        ("ABCD2345", now > 0L)
      } else {
        assert_eq(req.url, target + "/BCDE2345")
        trace.push("B")
        if now == 0L {
          return { status: 503, headers: { "Retry-After": "1" }, body: b"", }
        }
        ("BCDE2345", false)
      }
      let doc : Json = {
        "key": key,
        "version": 9,
        "library": { "type": "group", "id": 7 },
        "data": { "itemType": "book", "deleted": deleted },
      }
      {
        status: 200,
        headers: { "Zotero-Server-ID": instance, "Last-Modified-Version": "9" },
        body: @utf8.encode(doc.stringify()),
      }
    },
  }
  let grant = client.authorize("Fixture")
  trace.clear()
  reads_active = true
  let items = client.group_library(GroupId::parse("7")).items()
  let op = items.create_batch([
    NewItem::note(Text("A"), parent=ItemKey::parse("ABCD2345")),
    NewItem::note(Text("B"), parent=ItemKey::parse("BCDE2345")),
  ])
  let error = batch_submit_error(op, grant)
  assert_true(
    error.reason is InputError &&
    error.item_key.map(k => k.0) == Some("ABCD2345"),
  )
  assert_true(op.outcomes() is None)
  assert_eq(trace, ["root", "A", "B", "wait", "B", "root", "A"])
  assert_true(
    items.create_batch([NewItem::note(Text("no parent"))]).submit(grant)
    is [Failed(400)],
  )
}

///|
async test "group create_batch shares the dispatch gate with another client's personal creation" {
  check_group_creation_gate(false)
}

///|
async test "group create_many shares the dispatch gate with another client's personal creation" {
  check_group_creation_gate(true)
}

///|
async fn check_group_creation_gate(many : Bool) -> Unit {
  let instance = if many { "group-many-gate" } else { "group-batch-gate" }
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let attempting = @async.Semaphore(1, initial_value=0)
  let trace = []
  let personal = create_fixture(instance, stage => {
    if stage == "response" {
      trace.push("personal held")
      entered.release()
      release.acquire()
      trace.push("personal released")
    }
  })
  let base = create_fixture(instance, _ => (), key="GroupSynthetic")
  let client = {
    ..base,
    open_creation: (service, req) => {
      assert_eq(service, "127.0.0.1:1")
      assert_eq(req.url, "http://127.0.0.1:1/api/groups/7/items")
      assert_eq(req.headers.get("Zotero-API-Key"), Some("GroupSynthetic"))
      trace.push("group transport")
      (base.open_creation)(service, req)
    },
  }
  let personal_grant = personal.authorize("Personal fixture")
  let grant = client.authorize("Group fixture")
  let items = client.group_library(GroupId::parse("7")).items()
  let draft = NewItem::note(Text("note"))
  let (submit, check_waiting, check_completed) : (
    async () -> Unit,
    () -> Unit raise,
    () -> Unit raise,
  ) = if many {
    let op = items.create_many(Array::make(51, draft))
    (
      () => op.submit_next(grant),
      () => {
        let pending = op.outcomes()
        assert_eq(pending.length(), 51)
        assert_true(
          op.next_index() == Some(0) &&
          pending.iter().all(outcome => outcome is None),
        )
      },
      () => {
        let completed = op.outcomes()
        assert_eq(completed.length(), 51)
        assert_true(
          op.next_index() == Some(50) &&
          completed[0] is Some(Failed(400)) &&
          completed[50] is None,
        )
      },
    )
  } else {
    let op = items.create_batch([draft])
    (
      () => assert_true(op.submit(grant) is [Failed(400)]),
      () => assert_true(op.outcomes() is None),
      () => assert_true(op.outcomes() is Some([Failed(400)])),
    )
  }
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      let first = tasks.spawn(() => one_note(personal).submit(personal_grant))
      entered.acquire()
      let second = tasks.spawn(() => {
        attempting.release()
        submit()
      })
      attempting.acquire()
      @async.pause()
      assert_eq(trace, ["personal held"])
      check_waiting()
      release.release()
      assert_true(first.wait() is Failed(400))
      second.wait()
      check_completed()
      assert_eq(trace, ["personal held", "personal released", "group transport"])
    }
  })
}

///|
async test "group create_batch preserves group evidence and never replays on cancellation" {
  let target = "http://127.0.0.1:1/api/groups/9007199254740993/items"
  for phase in ["response", "second page"] {
    let instance = "group-batch-cancel-" + phase
    let reached = @async.Semaphore(1, initial_value=0)
    let trace = []
    let base = create_fixture(instance, stage => {
      if stage == "response" && phase == "response" {
        reached.release()
        @async.sleep(60000)
      }
    })
    let client = {
      ..base,
      open_creation: (service, req) => {
        assert_eq(req.url, target)
        trace.push("POST")
        let wire = (base.open_creation)(service, req)
        {
          ..wire,
          read: () => {
            b"{\"successful\":{\"0\":{\"key\":\"ABCD2345\",\"version\":9007199254740997,\"library\":{\"type\":\"group\",\"id\":9007199254740993},\"data\":{\"itemType\":\"note\",\"note\":\"normalized\"}}},\"success\":{\"0\":\"ABCD2345\",\"1\":\"QQQQ2345\"},\"failed\":{},\"unchanged\":{}}"
          },
        }
      },
      send: (req, _) => {
        if req.operation == "server_info" {
          trace.push("root")
          return prompt_root(instance)
        }
        let query = "&limit=100&sort=dateModified&direction=desc"
        if req.url == target + "?start=1" + query {
          trace.push("page 2")
          reached.release()
          @async.sleep(60000)
        }
        assert_eq(req.url, target + "?start=0" + query)
        trace.push("page 1")
        {
          status: 200,
          headers: {
            "Total-Results": "2",
            "Last-Modified-Version": "8",
            "Zotero-Server-ID": instance,
          },
          body: b"[{\"key\":\"BBBB2345\",\"version\":1,\"library\":{\"type\":\"group\",\"id\":9007199254740993},\"data\":{\"itemType\":\"note\",\"note\":\"<p>body</p>\"}}]",
        }
      },
    }
    let grant = client.authorize("Fixture")
    trace.clear()
    let items = client.group_library(GroupId::parse("9007199254740993")).items()
    let drafts = Array::make(2, NewItem::note(Text("body")))
    let op = items.create_batch(drafts)
    @async.with_timeout(5000, () => {
      @async.with_task_group() <| tasks => {
        let pending = tasks.spawn(() => op.submit(grant), allow_failure=true)
        reached.acquire()
        pending.cancel()
        expect_cancelled(pending)
        let saved = op.outcomes().unwrap()
        if phase == "response" {
          assert_true(saved is [Unknown(_), Unknown(_)])
          assert_eq(trace, ["root", "POST"])
        } else {
          assert_true(
            saved is [Created(k, v), Unknown(_)] &&
            k.0 == "ABCD2345" &&
            v.0 == 9007199254740997L,
          )
          assert_eq(trace, ["root", "POST", "root", "page 1", "page 2"])
        }
        for i, result in saved {
          guard result is Unknown(u) else { continue }
          assert_true(
            u.index == i && u.library is Group(g) && g.0 == 9007199254740993L,
          )
          assert_true(
            u.server_id.0 == instance &&
            !u.checked_complete &&
            u.parent is None &&
            u.parent_version is None,
          )
          if phase == "response" {
            assert_true(
              u.failure.reason is Connection &&
              u.failure.http_status is None &&
              u.response_keys.is_empty() &&
              u.candidates.is_empty(),
            )
          } else {
            assert_true(
              u.failure.reason is InvalidResponse &&
              u.failure.http_status == Some(200),
            )
            assert_eq(u.response_keys.map(k => k.0), ["QQQQ2345"])
            assert_eq(u.candidates.map(k => k.0), ["BBBB2345"])
          }
        }
        let before = trace.length()
        assert_true(batch_submit_error(op, grant).reason is InputError)
        assert_true(
          batch_submit_error(items.create_batch(drafts), grant).reason
          is AuthRequired,
        )
        assert_eq(trace.length(), before)
      }
    })
  }
}
