///|
async test "create_many keeps empty input local without consuming permission" {
  create_service(conn => send_created(conn, batch_report(1)), remember=false, (
    client,
    paths,
    tokens,
    _,
  ) => {
    let items = client.personal_library().items()
    let grant = client.authorize("Synthetic empty operation")
    paths.clear()
    let op = items.create_many([])
    assert_eq(op.outcomes().length(), 0)
    assert_true(op.next_index() is None)
    try op.submit_next(grant) catch {
      @zotctl.ClientError(f) => {
        assert_true(f.reason is InputError)
        assert_eq(f.operation, "items.create_many")
      }
      e => raise e
    } noraise {
      _ => fail("empty operation accepted")
    }
    assert_true(paths.is_empty())
    ignore(
      items.create_batch([@zotctl.NewItem::note(Text("fixture"))]).submit(grant),
    )
    assert_eq(tokens.length(), 1)
  })
}

///|
async test "create_many dispatches successive immutable chunks only on demand" {
  let mut report = Json::empty_object()
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, payloads) => {
      let grant = client.authorize("Synthetic chunks")
      let root = "/api/"
      let list = "/api/users/0/items"
      let a = @zotctl.ItemKey::parse("ABCD2345")
      let b = @zotctl.ItemKey::parse("BCDE2345")
      let c = @zotctl.ItemKey::parse("CDEF2345")
      let boundary = @zotctl.NewItem::note(Text("跨界"), parent=b)
      let child = @zotctl.NewItem::note(Text("读 & 写"), parent=a)
      let other = @zotctl.NewItem::note(Html("尾"), parent=c)
      for
        (size, chunks) in [
          (1, [1]),
          (50, [50]),
          (51, [50, 1]),
          (100, [50, 50]),
          (101, [50, 50, 1]),
        ] {
        paths.clear()
        tokens.clear()
        payloads.clear()
        let input = Array::make(size, child)
        if size == 101 {
          input[49] = boundary
          input[50] = boundary
          input[100] = other
        }
        let op = client.personal_library().items().create_many(input)
        input[0] = other
        input.clear()
        assert_true(paths.is_empty())
        assert_eq(op.next_index(), Some(0))
        assert_eq(op.outcomes().length(), size)
        assert_true(op.outcomes().iter().all(out => out is None))
        let mut sent = 0
        for index, length in chunks {
          let last = size == 101 && index == 2
          let crossing = if size != 101 {
            None
          } else if index == 0 {
            Some(49)
          } else if index == 1 {
            Some(0)
          } else {
            None
          }
          fn body_parent(position : Int32) -> String {
            if last {
              c.0
            } else if crossing == Some(position) {
              b.0
            } else {
              a.0
            }
          }
          let parent_reads = if last {
            [list + "/" + c.0]
          } else if crossing == Some(49) {
            [list + "/" + a.0, list + "/" + b.0]
          } else if crossing == Some(0) {
            [list + "/" + b.0, list + "/" + a.0]
          } else {
            [list + "/" + a.0]
          }
          guard batch_report(length)
            is { "successful": Object(objects), "success": Object(keys), .. } else {
            fail("fixture")
          }
          for position in 0..<length {
            let pos = position.to_string()
            guard keys.get(pos) is Some(String(key)) else {
              fail("fixture key")
            }
            objects[pos] = batch_created_note(key, Some(body_parent(position)))
          }
          report = {
            "successful": Json::object(objects),
            "success": Json::object(keys),
            "failed": {},
            "unchanged": {},
          }
          paths.clear()
          op.submit_next(grant)
          sent += length
          assert_eq(paths, [root, ..parent_reads, list])
          assert_eq(tokens.length(), index + 1)
          assert_eq(
            payloads[index],
            Json::array(
              Array::makei(length, position => {
                "itemType": "note",
                "parentItem": body_parent(position),
                "note": if last {
                  "尾"
                } else if crossing == Some(position) {
                  "<p>跨界</p>"
                } else {
                  "<p>读 &amp; 写</p>"
                },
              }),
            ),
          )
          assert_eq(
            op.next_index(),
            if sent < size {
              Some(sent)
            } else {
              None
            },
          )
          let outcomes = op.outcomes()
          assert_eq(outcomes.length(), size)
          for i, out in outcomes {
            if i < sent {
              let offset = i % 50
              let expected = "ABCDEF" +
                (offset / 8 + 2).to_string() +
                (offset % 8 + 2).to_string()
              assert_true(
                out is Some(Created(k, v)) && k.0 == expected && v.0 == 7L,
              )
            } else {
              assert_true(out is None)
            }
          }
        }
        assert_eq(Set::from_array(tokens).length(), chunks.length())
        paths.clear()
        try op.submit_next(grant) catch {
          @zotctl.ClientError(f) =>
            assert_true(
              f.reason is InputError && f.operation == "items.create_many",
            )
          e => raise e
        } noraise {
          _ => fail("unexpected extra batch")
        }
        assert_true(paths.is_empty())
      }
    },
    get=(req, conn) => batch_parent(conn, req.path[19:].to_owned()),
  )
}

///|
async test "create_many preserves global mixed outcomes and scans only matching unconfirmed drafts" {
  let mut report = batch_report(50)
  let parent = "BCDE2345"
  let next_parent = "CDEF2345"
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, payloads) => {
      let grant = client.authorize("Synthetic mixed report")
      let draft = @zotctl.NewItem::note(Text("first"))
      let all = Array::make(101, draft)
      all[50] = @zotctl.NewItem::note(
        Text("match"),
        parent=@zotctl.ItemKey::parse(parent),
      )
      all[52] = @zotctl.NewItem::note(
        Text("different"),
        parent=@zotctl.ItemKey::parse(parent),
      )

      all[100] = @zotctl.NewItem::note(
        Text("third"),
        parent=@zotctl.ItemKey::parse(next_parent),
      )
      let op = client.personal_library().items().create_many(all)
      op.submit_next(grant)
      let first = op.outcomes()
      paths.clear()
      report = {
        "successful": {
          "2": batch_created_note("CCCC2345", Some(parent)),
          "0": batch_created_note("DDDD2345", Some(parent)),
        },
        "success": { "2": "CCCC2345", "0": "EEEE2345" },
        "failed": { "1": { "key": "", "code": 404, "message": "synthetic" } },
        "unchanged": {},
      }
      // Position 2 must match the successful note's parent, independent of 0.
      op.submit_next(grant)
      let second = op.outcomes()
      guard second[50] is Some(Unknown(u)) else {
        fail("expected mixed unknown")
      }
      assert_eq(u.index, 50)
      assert_true(
        u.server_id.0 == "writer" &&
        u.parent is Some(k) &&
        k.0 == parent &&
        u.parent_version is Some(v) &&
        v.0 == 7L,
      )
      assert_true(
        u.failure.reason is InvalidResponse &&
        u.failure.http_status == Some(200),
      )
      assert_eq(u.response_keys.map(k => k.0), ["DDDD2345", "EEEE2345"])
      assert_eq(u.candidates.map(k => k.0), ["FFFF2345"])
      assert_true(
        u.checked_complete &&
        second[51] is Some(Failed(404)) &&
        second[52] is Some(Created(k, _)) &&
        k.0 == "CCCC2345",
      )
      for i in 0..<50 {
        assert_true(
          first[i] is Some(Created(a, av)) &&
          second[i] is Some(Created(b, bv)) &&
          a.0 == b.0 &&
          av.0 == bv.0,
        )
      }
      assert_true(
        first[50] is None && first[100] is None && second[100] is None,
      )
      u.response_keys.clear()
      u.candidates.clear()
      second[50] = None
      assert_eq(tokens.length(), 2)
      assert_eq(op.next_index(), Some(100))
      assert_eq(paths.length(), 5)
      assert_eq(paths[:4].to_owned(), [
        "/api/",
        "/api/users/0/items/" + parent,
        "/api/users/0/items",
        "/api/",
      ])
      assert_true(paths[4].has_prefix("/api/users/0/items?start=0"))
      paths.clear()
      report = {
        "successful": { "0": batch_created_note("ABCDEF22", Some(next_parent)) },
        "success": { "0": "ABCDEF22" },
        "failed": {},
        "unchanged": {},
      }
      op.submit_next(grant)
      let completed = op.outcomes()
      assert_eq(paths, [
        "/api/",
        "/api/users/0/items/" + next_parent,
        "/api/users/0/items",
      ])
      assert_eq(payloads[2], [
        {
          "itemType": "note",
          "note": "<p>third</p>",
          "parentItem": next_parent,
        },
      ])
      assert_true(completed[100] is Some(Created(k, _)) && k.0 == "ABCDEF22")
      guard completed[50] is Some(Unknown(saved)) else { fail("lost evidence") }
      assert_eq(saved.response_keys.map(k => k.0), ["DDDD2345", "EEEE2345"])
      assert_eq(saved.candidates.map(k => k.0), ["FFFF2345"])
      assert_true(completed[51] is Some(Failed(404)) && op.next_index() is None)
    },
    get=(req, conn) => {
      if !req.path.contains("?") {
        return batch_parent(conn, req.path[19:].to_owned())
      }
      batch_scan_page(conn, "6", [
        batch_created_note("ABCDEF22", Some(parent), note="<p>match</p>"),
        batch_created_note("CCCC2345", Some(parent), note="<p>match</p>"),
        batch_created_note("FFFF2345", Some(parent), note="<p>match</p>"),
        batch_created_note("GGGG2345", Some(parent), note="<p>wrong</p>"),
        batch_created_note("HHHH2345", None, note="<p>match</p>"),
        {
          "key": next_parent,
          "version": 7,
          "library": { "type": "user", "id": 0 },
          "data": { "itemType": "book", "title": "Next chunk only" },
        },
      ])
    },
  )
}

///|
async fn many_error(
  op : @zotctl.CreateManyOperation,
  grant : @zotctl.Authorization,
) -> @zotctl.Failure {
  try op.submit_next(grant) catch {
    @zotctl.ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected submit_next error")
  }
}

///|
async fn switching_many_service(
  current : () -> (String, String),
  run : async (String, Array[String]) -> Unit,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let url = "http://\{server.local_addr()}/api/"
  let paths = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        paths.push(req.path)
        let (id, key) = current()
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "X-Zotero-Version": "10.0.11",
          "Zotero-Server-ID": id,
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": "44",
          "Last-Modified-Version": "12",
        }
        match req.path {
          "/api/" => {
            assert_true(req.meth is Get)
            conn.send_response(200, "Synthetic root", extra_headers=headers)
          }
          "/api/local/authorize" => {
            assert_true(req.meth is Post)
            ignore(conn.read_all())
            conn.send_response(200, "Synthetic permit", extra_headers=headers)
            let doc : Json = { "key": key, "remember": false }
            conn.write(@utf8.encode(doc.stringify()))
          }
          "/api/users/0/items" => {
            assert_true(
              req.meth is Post &&
              req.headers.get("Zotero-Server-ID") == Some(id) &&
              req.headers.get("Zotero-API-Key") == Some(key),
            )
            guard @json.parse(@utf8.decode(conn.read_all())) is Array(drafts) else {
              fail("expected batch")
            }
            conn.send_response(200, "Synthetic report", extra_headers=headers)
            conn.write(@utf8.encode(batch_report(drafts.length()).stringify()))
          }
          _ => fail("unexpected request")
        }
        conn.end_response()
      })
    }
    run(url, paths)
  }
}

///|
async test "create_many fixes the first permitted identity before discovering a different instance" {
  check_create_many_fixed_identity(false)
}

///|
async test "group create_many fixes the first permitted identity before discovering a different instance" {
  check_create_many_fixed_identity(true)
}

///|
async fn check_create_many_fixed_identity(group : Bool) -> Unit {
  let id_a = "many-binding-a"
  let id_b = "many-binding-b"
  let mut id = id_a
  switching_many_service(
    () => (id, if id == id_a { "OnlySyntheticA" } else { "OnlySyntheticB" }),
    (url, paths) => {
      let client_a = @zotctl.Client::new(base_url=url)
      let a = client_a.authorize("Synthetic A")
      let target = @zotctl.Client::new(base_url=url)
      let items = if group {
        group_batch_items(target, "7")
      } else {
        target.personal_library().items()
      }
      let op = items.create_many([@zotctl.NewItem::note(Text("draft"))])
      id = id_b
      let client_b = @zotctl.Client::new(base_url=url)
      let b = client_b.authorize("Synthetic B")
      paths.clear()
      assert_true(many_error(op, a).reason is InstanceChanged)
      assert_eq(paths, ["/api/"])
      paths.clear()
      assert_true(many_error(op, b).reason is InstanceChanged)
      assert_true(many_error(op, a).reason is InstanceChanged)
      assert_true(paths.is_empty())
      assert_eq(op.next_index(), Some(0))
      assert_true(op.outcomes() is [None])
      assert_false(a.remember || b.remember)
      let draft = @zotctl.NewItem::note(Text("proof of unspent grant"))
      id = id_a
      assert_true(
        client_a.personal_library().items().create_batch([draft]).submit(a)
        is [Created(_, _)],
      )
      id = id_b
      assert_true(
        client_b.personal_library().items().create_batch([draft]).submit(b)
        is [Created(_, _)],
      )
      assert_eq(paths, [
        "/api/", "/api/users/0/items", "/api/", "/api/users/0/items",
      ])
    },
  )
}

///|
async test "create_many excludes replaced permission secrets from later reports checks and parent reads" {
  let old = "ABCD6789"
  let mut key = old
  let mut report = batch_report(50)
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let first = client.authorize("Synthetic original")
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(Text("body"))
      let all = Array::make(101, draft)
      all[100] = @zotctl.NewItem::note(
        Text("child"),
        parent=@zotctl.ItemKey::parse(old),
      )
      let op = items.create_many(all)
      op.submit_next(first)
      let saved = op.outcomes()
      key = "JKLM6789"
      let second = client.authorize("Synthetic replacement")
      report = {
        "successful": {
          "0": batch_created_note(old, None),
          "1": batch_created_note("BBBB2345", None),
        },
        "success": { "0": old, "1": old },
        "failed": {},
        "unchanged": {},
      }
      paths.clear()
      op.submit_next(second)
      assert_eq(tokens.length(), 2)
      let snapshot = op.outcomes()
      guard snapshot[50] is Some(Unknown(a)) && snapshot[51] is Some(Unknown(b)) else {
        fail("historical key confirmed")
      }
      assert_true(
        a.failure.reason is InvalidResponse &&
        b.failure.reason is InvalidResponse,
      )
      assert_true(a.response_keys.is_empty())
      assert_eq(b.response_keys.map(k => k.0), ["BBBB2345"])
      assert_eq(a.candidates.map(k => k.0), ["CCCC2345"])
      assert_eq(b.candidates.map(k => k.0), ["CCCC2345"])
      assert_true(saved[50] is None)
      assert_eq(op.next_index(), Some(100))
      let third = client.authorize("Synthetic unconsumed")
      paths.clear()
      let failure = many_error(op, third)
      assert_true(failure.reason is InputError && failure.item_key is None)
      assert_true(paths.is_empty() && op.outcomes()[100] is None)
      assert_eq(op.next_index(), Some(100))
      report = batch_report(1)
      assert_true(items.create_batch([draft]).submit(third)[0] is Created(_, _))
      assert_eq(tokens.length(), 3)
    },
    remember=false,
    active_key=() => key,
    get=(req, conn) => {
      assert_true(req.path.contains("start=0"))
      batch_scan_page(conn, "2", [
        batch_created_note(old, None, note="<p>body</p>"),
        batch_created_note("CCCC2345", None, note="<p>body</p>"),
      ])
    },
  )
}

///|
async test "create_many leaves the next chunk undispatched when permission or preflight fails" {
  check_create_many_preflight_retry(false)
}

///|
async test "group create_many leaves the next chunk undispatched when permission or preflight fails" {
  check_create_many_preflight_retry(true)
}

///|
async fn check_create_many_preflight_retry(group : Bool) -> Unit {
  let target = if group { "/api/groups/7/items" } else { "/api/users/0/items" }
  let mut report = if group {
    group_many_report("7", Array::make(50, { "note": "first" }))
  } else {
    batch_report(50)
  }
  let mut missing = true
  let mut discovered = "writer"
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, payloads) => {
      let items = if group {
        group_batch_items(client, "7")
      } else {
        client.personal_library().items()
      }
      let first = client.authorize("Synthetic first batch")
      let drafts = Array::make(50, @zotctl.NewItem::note(Text("first")))
      let parent = "ABCD2345"
      drafts.push(
        @zotctl.NewItem::note(
          Text("last"),
          parent=@zotctl.ItemKey::parse(parent),
        ),
      )
      let op = items.create_many(drafts)
      op.submit_next(first)
      let original = op.outcomes()
      assert_eq(original.length(), 51)
      paths.clear()
      assert_true(many_error(op, first).reason is AuthRequired)
      assert_true(paths.is_empty())
      create_service(conn => send_created(conn, batch_report(1)), nested=true, (
        other,
        foreign,
        _,
        _,
      ) => {
        let grant = other.authorize("Synthetic other port")
        foreign.clear()
        assert_true(many_error(op, grant).reason is InstanceChanged)
        assert_true(paths.is_empty() && foreign.is_empty())
      })
      let fresh = client.authorize("Synthetic next batch")
      paths.clear()
      assert_true(many_error(op, fresh).reason is NotFound)
      assert_eq(paths, ["/api/", target + "/ABCD2345"])
      paths.clear()
      missing = false
      discovered = "changed-instance"
      assert_true(many_error(op, fresh).reason is InstanceChanged)
      assert_eq(paths, ["/api/"])
      let saved = op.outcomes()
      assert_eq(saved.length(), 51)
      for i in 0..<50 {
        assert_true(
          original[i] is Some(Created(a, av)) &&
          saved[i] is Some(Created(b, bv)) &&
          a.0 == b.0 &&
          av.0 == bv.0,
        )
      }
      assert_true(
        saved[50] is None && op.next_index() == Some(50) && tokens.length() == 1,
      )
      discovered = "writer"
      paths.clear()
      report = {
        "success": { "0": "BBBB2345" },
        "successful": {
          "0": if group {
            group_batch_note("7", "BBBB2345", Some(parent))
          } else {
            batch_created_note("BBBB2345", Some(parent))
          },
        },
        "failed": {},
        "unchanged": {},
      }
      op.submit_next(fresh)
      let completed = op.outcomes()
      assert_eq(completed.length(), 51)
      assert_true(
        completed[50] is Some(Created(k, _)) &&
        k.0 == "BBBB2345" &&
        op.next_index() is None,
      )
      assert_eq(paths, ["/api/", target + "/ABCD2345", target])
      assert_eq(payloads.length(), 2)
      assert_eq(payloads[1], [
        { "itemType": "note", "note": "<p>last</p>", "parentItem": parent },
      ])
    },
    remember=false,
    discovered_id=() => discovered,
    write_paths=[target],
    get=(req, conn) => {
      assert_eq(req.path, target + "/ABCD2345")
      if missing {
        conn.send_response(404, "Missing")
      } else if group {
        group_write_parent(conn, "7", "7")
      } else {
        batch_parent(conn, "ABCD2345")
      }
    },
  )
}

///|
priv enum ManySecondBatchFailure {
  Reject401
  Disconnect
  RepeatedToken412
}

///|
async test "create_many advances past rejected disconnected and repeated-token batches without replay" {
  for
    (mode, group) in [
      (Reject401, false),
      (Disconnect, false),
      (RepeatedToken412, false),
      (Reject401, true),
    ] {
    let target = if group {
      "/api/groups/7/items"
    } else {
      "/api/users/0/items"
    }
    let report = n => {
      if group {
        group_many_report("7", Array::make(n, { "note": "normalized" }))
      } else {
        batch_report(n)
      }
    }
    let mut post = 0
    let mut active_key = "SyntheticOriginalKey"
    create_service(
      conn => {
        post += 1
        match (post, mode) {
          (1, _) => send_created(conn, report(50))
          (2, Reject401) =>
            conn.send_response(401, "Synthetic rejection", extra_headers={
              "Zotero-Server-ID": "writer",
            })
          (2, RepeatedToken412) =>
            conn.send_response(412, "Synthetic repeated token", extra_headers={
              "Zotero-Server-ID": "writer",
            })
          (2, Disconnect) => {
            conn.send_response(200, "Partial", extra_headers={
              "Zotero-Server-ID": "writer",
              "Content-Length": "999",
            })
            conn.write(b"partial")
            conn.flush_partial_data()
            conn.close()
          }
          (3, _) => send_created(conn, report(1))
          _ => fail("unexpected extra write")
        }
      },
      (client, paths, tokens, payloads) => {
        let drafts = Array::make(101, @zotctl.NewItem::note(Text("body")))
        drafts[100] = @zotctl.NewItem::note(Text("remainder"))
        let items = if group {
          group_batch_items(client, "7")
        } else {
          client.personal_library().items()
        }
        let op = items.create_many(drafts)
        let grant = client.authorize("Synthetic fixture")
        op.submit_next(grant)
        paths.clear()
        if mode is Reject401 {
          let f = many_error(op, grant)
          assert_true(
            f.reason is AuthRequired &&
            f.http_status == Some(401) &&
            f.operation == "items.create_batch",
          )
        } else {
          op.submit_next(grant)
        }
        assert_eq(tokens.length(), 2)
        let saved = op.outcomes()
        assert_eq(saved.length(), 101)
        assert_eq(op.next_index(), Some(100))
        assert_true(
          saved[0] is Some(Created(k, _)) &&
          k.0 == "ABCDEF22" &&
          saved[100] is None,
        )
        for i in 50..<100 {
          match (mode, saved[i]) {
            (Reject401, Some(Rejected(f))) =>
              assert_true(
                f.reason is AuthRequired && f.http_status == Some(401),
              )
            (Disconnect, Some(Unknown(u))) =>
              assert_true(
                u.index == i &&
                u.failure.reason is Connection &&
                u.failure.http_status == Some(200) &&
                u.checked_complete,
              )
            (RepeatedToken412, Some(Unknown(u))) =>
              assert_true(
                u.index == i &&
                u.failure.reason is HttpError &&
                u.failure.http_status == Some(412) &&
                u.checked_complete,
              )
            _ => fail("missing second batch outcome")
          }
        }
        if mode is Reject401 {
          assert_eq(paths, ["/api/", target])
        } else {
          assert_eq(paths.length(), 4)
          assert_eq(paths[:3].to_owned(), ["/api/", target, "/api/"])
          assert_true(paths[3].contains("start=0"))
        }
        let next = if mode is Reject401 {
          active_key = "SyntheticReplacementKey"
          client.authorize("Synthetic replacement")
        } else {
          grant
        }
        paths.clear()
        op.submit_next(next)
        assert_eq(paths, ["/api/", target])
        assert_eq(payloads.length(), 3)
        assert_eq(payloads[2], [
          { "itemType": "note", "note": "<p>remainder</p>" },
        ])
        assert_eq(tokens.length(), 3)
        let completed = op.outcomes()
        assert_eq(completed.length(), 101)
        assert_true(
          completed[100] is Some(Created(_, _)) && op.next_index() is None,
        )
      },
      // The server compares the actual Zotero-API-Key on each POST to this key.
      active_key=() => active_key,
      get=batch_scan_empty,
      write_paths=[target],
    )
  }
}

///|
async test "create_many rejects an instance colliding with an earlier secret before instance mismatch" {
  let old_secret = "ABCD6789"
  let mut id = "many-original-instance"
  let mut key = old_secret
  switching_many_service(() => (id, key), (url, paths) => {
    let target = @zotctl.Client::new(base_url=url)
    let original = target.authorize("Synthetic original instance")
    let draft = @zotctl.NewItem::note(Text("fixture"))
    let op = target
      .personal_library()
      .items()
      .create_many(Array::make(51, draft))
    op.submit_next(original)
    id = old_secret
    key = "DifferentSyntheticKey"
    let other = @zotctl.Client::new(base_url=url)
    let collision = other.authorize("Synthetic colliding instance")
    paths.clear()
    let failure = many_error(op, collision)
    assert_true(failure.reason is InputError)
    assert_true(
      failure.operation == "items.create_batch" && failure.item_key is None,
    )
    assert_true(paths.is_empty() && op.next_index() == Some(50))
    let snapshot = op.outcomes()
    assert_true(
      snapshot[0] is Some(Created(k, _)) &&
      k.0 == "ABCDEF22" &&
      snapshot[50] is None,
    )
    assert_true(
      other.personal_library().items().create_batch([draft]).submit(collision)
      is [Created(_, _)],
    )
  })
}
