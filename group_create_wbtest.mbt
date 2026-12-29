///|
async test "group CreateOperation serializes transport with another client's personal write" {
  let id = "group-write-gate"
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let attempting = @async.Semaphore(1, initial_value=0)
  let stages = []
  let personal = create_fixture(id, stage => {
    if stage == "response" {
      stages.push("personal held")
      entered.release()
      release.acquire()
      stages.push("personal released")
    }
  })
  let base = create_fixture(id, _ => (), key="GroupSynthetic")
  let group = {
    ..base,
    open_creation: (service, req) => {
      assert_eq(service, "127.0.0.1:1")
      assert_eq(req.headers.get("Zotero-API-Key"), Some("GroupSynthetic"))
      assert_eq(req.url, "http://127.0.0.1:1/api/groups/9007199254740993/items")
      stages.push("group transport")
      (base.open_creation)(service, req)
    },
  }
  let personal_grant = personal.authorize("Personal fixture")
  let group_grant = group.authorize("Group fixture")
  let personal_op = one_note(personal)
  let group_op = group
    .group_library(GroupId::parse("9007199254740993"))
    .items()
    .create(NewItem::note(Text("body")))
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      let first = tasks.spawn(() => personal_op.submit(personal_grant))
      entered.acquire()
      let second = tasks.spawn(() => {
        attempting.release()
        group_op.submit(group_grant)
      })
      attempting.acquire()
      @async.pause()
      assert_eq(stages, ["personal held"])
      assert_true(group_op.outcome() is None)
      release.release()
      assert_true(first.wait() is Failed(400))
      assert_true(second.wait() is Failed(400))
      assert_eq(stages, [
        "personal held", "personal released", "group transport",
      ])
    }
  })
}

///|
async test "group CreateOperation cancellation after dispatch preserves the group outcome" {
  let reached = @async.Semaphore(1, initial_value=0)
  let stages = []
  let client = create_fixture("group-write-cancel", stage => {
    stages.push(stage)
    if stage == "response" {
      reached.release()
      @async.sleep(60000)
    }
  })
  let grant = client.authorize("Synthetic group writer")
  let items = client.group_library(GroupId::parse("9007199254740993")).items()
  let draft = NewItem::note(Text("SecretDraft"))
  let op = items.create(draft)
  stages.clear()
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      let task = tasks.spawn(() => op.submit(grant), allow_failure=true)
      reached.acquire()
      task.cancel()
      expect_cancelled(task)
      guard op.outcome() is Some(Unknown(u)) else {
        fail("missing uncertain dispatch")
      }
      assert_true(u.library is Group(g) && g.0 == 9007199254740993L)
      assert_eq(u.server_id.0, "group-write-cancel")
      assert_eq(u.index, 0)
      assert_true(u.parent is None && u.parent_version is None)
      assert_true(
        u.failure.reason is Connection &&
        u.failure.http_status is None &&
        u.failure.item_key is None,
      )
      assert_eq(u.failure.operation, "items.create")
      assert_true(
        u.response_keys.is_empty() &&
        u.candidates.is_empty() &&
        !u.checked_complete,
      )
      assert_true(create_error(op, grant).reason is InputError)
      assert_true(
        create_error(items.create(draft), grant).reason is AuthRequired,
      )
      assert_eq(stages, ["root", "connect", "headers", "body", "response"])
    }
  })
}
