///|
async fn many_fixture_failure(
  op : CreateManyOperation,
  grant : Authorization,
) -> Failure {
  try op.submit_next(grant) catch {
    ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected next batch failure")
  }
}

///|
async test "create_many repeats preflight and keeps the unsent token after connection failure" {
  let id = "many-connection"
  let events = []
  let tokens = []
  let mut blocked = false
  let base = create_fixture(id, stage => events.push(stage))
  let client = {
    ..base,
    send: (req, _) => {
      if req.operation == "server_info" {
        events.push("root")
        return prompt_root(id)
      }
      assert_true(req.url.has_suffix("/ABCD2345"))
      events.push("parent")
      batch_parent_reply(id, "ABCD2345", false)
    },
    open_creation: (service, req) => {
      tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
      if blocked {
        fail("synthetic connection failure")
      }
      (base.open_creation)(service, req)
    },
    send_auth: (_, _, _) => {
      status: 200,
      headers: { "Zotero-Server-ID": id },
      body: b"{\"key\":\"SyntheticConnection\",\"remember\":true}",
    },
  }
  let grant = client.authorize("Synthetic fixture")
  let drafts = Array::make(50, NewItem::note(Text("body")))
  drafts.push(NewItem::note(Text("last"), parent=ItemKey::parse("ABCD2345")))
  let op = client.personal_library().items().create_many(drafts)
  op.submit_next(grant)
  events.clear()
  blocked = true
  assert_true(many_fixture_failure(op, grant).reason is Connection)
  assert_eq(events, ["root", "parent"])
  assert_true(
    op.next_index() == Some(50) &&
    op.outcomes()[0] is Some(Failed(400)) &&
    op.outcomes()[50] is None,
  )
  events.clear()
  blocked = false
  op.submit_next(grant)
  assert_eq(events, [
    "root", "parent", "connect", "headers", "body", "response", "read",
  ])
  assert_true(
    tokens.length() == 3 && tokens[0] != tokens[1] && tokens[1] == tokens[2],
  )
  assert_true(op.next_index() is None && op.outcomes()[50] is Some(Failed(400)))
}

///|
fn many_wire_report(
  count : Int32,
  partial : Bool,
  group~ : Bool = false,
) -> Bytes {
  let objects : Map[String, Json] = Map([])
  let keys : Map[String, Json] = Map([])
  let failures : Map[String, Json] = Map([])
  for i in 0..<count {
    if i == 0 {
      objects["0"] = {
        "key": "AAAA2345",
        "version": 1,
        "library": if group {
          { "type": "group", "id": 7 }
        } else {
          { "type": "user", "id": 0 }
        },
        "data": { "itemType": "note", "note": "<p>body</p>" },
      }
      keys["0"] = Json::string("AAAA2345")
    } else if partial && i == 1 {
      keys["1"] = Json::string("QQQQ2345")
    } else {
      failures[i.to_string()] = {
        "key": "",
        "code": 400,
        "message": "synthetic",
      }
    }
  }
  let report : Json = {
    "successful": Json::object(objects),
    "success": Json::object(keys),
    "failed": Json::object(failures),
    "unchanged": {},
  }
  @utf8.encode(report.stringify())
}

///|
priv enum ManyCancelPhase {
  Connecting
  SendingHeaders
  AwaitingResponse
  Scanning
}

///|
async test "create_many exposes the dispatch boundary across concurrent calls and cancellation" {
  @async.with_timeout(5000, () => {
    for
      (phase, group) in [
        (Connecting, false),
        (SendingHeaders, false),
        (Scanning, false),
        (Connecting, true),
        (AwaitingResponse, true),
        (Scanning, true),
      ] {
      let target = if group {
        "http://127.0.0.1:1/api/groups/7/items"
      } else {
        "http://127.0.0.1:1/api/users/0/items"
      }
      let id = match phase {
        Connecting => "many-cancel-connect"
        SendingHeaders => "many-cancel-headers"
        AwaitingResponse => "many-cancel-response"
        Scanning => "many-cancel-scan"
      }
      let reached = @async.Semaphore(1, initial_value=0)
      let mut blocked = true
      let mut connections = 0
      let mut dispatches = 0
      let mut pages = 0
      let mut grants = 0
      let tokens = []
      let lengths = []
      async fn stall() {
        reached.release()
        @async.sleep(60000)
      }
      let base = create_fixture(id, _ => ())
      let client = {
        ..base,
        send_auth: (_, _, _) => {
          grants += 1
          {
            status: 200,
            headers: { "Zotero-Server-ID": id },
            body: b"{\"key\":\"SyntheticCancel\",\"remember\":true}",
          }
        },
        send: (req, _) => {
          if req.operation == "server_info" {
            return prompt_root(id)
          }
          let start = if pages == 0 { 0 } else { 1 }
          assert_eq(
            req.url,
            target +
            "?start=\{start}&limit=100&sort=dateModified&direction=desc",
          )
          pages += 1
          if pages == 2 {
            stall()
          }
          assert_true(req.url.contains("start=0"))
          {
            status: 200,
            headers: {
              "Zotero-Server-ID": id,
              "Last-Modified-Version": "1",
              "Total-Results": "2",
            },
            body: if group {
              b"[{\"key\":\"BBBB2345\",\"version\":1,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"note\",\"note\":\"<p>body</p>\"}}]"
            } else {
              b"[{\"key\":\"BBBB2345\",\"version\":1,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>body</p>\"}}]"
            },
          }
        },
        open_creation: (service, req) => {
          assert_eq(req.url, target)
          connections += 1
          tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
          let second = connections == 2
          if second && blocked && phase is Connecting {
            stall()
          }
          let wire = (base.open_creation)(service, req)
          let mut count = 0
          {
            ..wire,
            start: () => {
              dispatches += 1
              if second && blocked && phase is SendingHeaders {
                stall()
              }
            },
            write: bytes => {
              guard @json.parse(@utf8.decode(bytes)) is Array(drafts) else {
                fail("not a batch")
              }
              count = drafts.length()
              lengths.push(count)
            },
            response: () => {
              if second && blocked && phase is AwaitingResponse {
                stall()
              }
              (wire.response)()
            },
            read: () => {
              many_wire_report(count, second && phase is Scanning, group~)
            },
          }
        },
      }
      let grant = client.authorize("Synthetic cancellation")
      let library = if group {
        client.group_library(GroupId::parse("7"))
      } else {
        client.personal_library()
      }
      let op = library
        .items()
        .create_many(Array::make(101, NewItem::note(Text("body"))))
      op.submit_next(grant)
      @async.with_task_group() <| tasks => {
        let running = tasks.spawn(
          () => op.submit_next(grant),
          allow_failure=true,
        )
        reached.acquire()
        let check = () => {
          let snapshot = op.outcomes()
          assert_eq(snapshot.length(), 101)
          assert_true(
            snapshot[0] is Some(Created(k, _)) &&
            k.0 == "AAAA2345" &&
            snapshot[100] is None,
          )
          if phase is Connecting {
            assert_true(
              snapshot[50] is None &&
              snapshot[99] is None &&
              op.next_index() == Some(50),
            )
          } else if phase is (SendingHeaders | AwaitingResponse) {
            assert_true(
              snapshot[50] is Some(Unknown(a)) &&
              a.index == 50 &&
              a.failure.reason is Connection &&
              a.failure.http_status is None &&
              (if group {
                a.library is Group(g) && g.0 == 7L
              } else {
                a.library is Personal
              }) &&
              snapshot[99] is Some(Unknown(b)) &&
              b.index == 99 &&
              op.next_index() == Some(100),
            )
          } else {
            assert_true(
              snapshot[50] is Some(Created(k, _)) &&
              k.0 == "AAAA2345" &&
              snapshot[99] is Some(Failed(400)) &&
              op.next_index() == Some(100),
            )
            guard snapshot[51] is Some(Unknown(u)) else {
              fail("missing scan state")
            }
            assert_true(
              u.index == 51 &&
              (if group {
                u.library is Group(g) && g.0 == 7L
              } else {
                u.library is Personal
              }) &&
              !u.checked_complete &&
              u.failure.reason is InvalidResponse,
            )
            assert_eq(u.response_keys.map(k => k.0), ["QQQQ2345"])
            assert_eq(u.candidates.map(k => k.0), ["BBBB2345"])
          }
        }
        check()
        let f = many_fixture_failure(op, grant)
        assert_true(
          f.reason is InputError && f.operation == "items.create_many",
        )
        assert_eq(connections, 2)
        assert_eq(dispatches, if phase is Connecting { 1 } else { 2 })
        running.cancel()
        expect_cancelled(running)
        check()
        assert_eq(connections, 2)
        blocked = false
        if phase is Connecting {
          op.submit_next(grant)
          assert_eq(tokens.length(), 3)
          assert_eq(tokens[1], tokens[2])
          let retried = op.outcomes()
          assert_eq(retried.length(), 101)
          assert_true(
            op.next_index() == Some(100) && retried[50] is Some(Created(_, _)),
          )
        }
        op.submit_next(grant)
        assert_eq(dispatches, 3)
        assert_eq(grants, 1)
        assert_eq(pages, if phase is Scanning { 2 } else { 0 })
        assert_eq(
          lengths,
          if phase is SendingHeaders {
            [50, 1]
          } else {
            [50, 50, 1]
          },
        )
        let completed = op.outcomes()
        assert_eq(completed.length(), 101)
        assert_true(
          op.next_index() is None && completed[100] is Some(Created(_, _)),
        )
      }
    }
  })
}

///|
async test "create_many keeps secrets from attempts that fail or are cancelled before dispatch" {
  for cancelled in [false, true] {
    let id = if cancelled { "many-secret-cancel" } else { "many-secret-fail" }
    let reached = @async.Semaphore(1, initial_value=0)
    let mut fail_connection = true
    let mut old_grant = true
    let mut posts = 0
    let base = create_fixture(id, _ => ())
    let client = {
      ..base,
      send_auth: (_, _, _) => {
        let key = if old_grant { "AAAA2345" } else { "NewSynthetic" }
        let body : Json = { "key": key, "remember": false }
        {
          status: 200,
          headers: { "Zotero-Server-ID": id },
          body: @utf8.encode(body.stringify()),
        }
      },
      open_creation: (service, req) => {
        if fail_connection {
          if cancelled {
            reached.release()
            @async.sleep(60000)
          }
          fail("synthetic connection failure")
        }
        let wire = (base.open_creation)(service, req)
        {
          ..wire,
          start: () => posts += 1,
          read: () => many_wire_report(1, false),
        }
      },
    }
    let first = client.authorize("Synthetic original")
    let op = client
      .personal_library()
      .items()
      .create_many([NewItem::note(Text("body"))])
    if cancelled {
      @async.with_timeout(3000, () => {
        @async.with_task_group() <| tasks => {
          let active = tasks.spawn(
            () => op.submit_next(first),
            allow_failure=true,
          )
          reached.acquire()
          active.cancel()
          expect_cancelled(active)
        }
      })
    } else {
      assert_true(many_fixture_failure(op, first).reason is Connection)
    }
    assert_true(
      op.next_index() == Some(0) && op.outcomes() is [None] && posts == 0,
    )
    old_grant = false
    fail_connection = false
    let second = client.authorize("Synthetic replacement")
    op.submit_next(second)
    guard op.outcomes() is [Some(Unknown(u))] else {
      fail("unsent secret returned as a key")
    }
    assert_true(
      u.failure.reason is InvalidResponse &&
      u.response_keys.is_empty() &&
      posts == 1,
    )
    // The first grant was still usable. Only its appearance as evidence is suppressed here.
    assert_true(one_note(client).submit(first) is Unknown(_))
    assert_eq(posts, 2)
  }
}
