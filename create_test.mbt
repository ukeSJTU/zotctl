///|
fn created_document(parent~ : Bool = false) -> Json {
  let key = "EFGH2345"
  let data : Json = if parent {
    { "itemType": "note", "parentItem": "ABCD2345", "note": "normalized" }
  } else {
    { "itemType": "note", "note": "normalized" }
  }
  let obj : Json = {
    "key": key,
    "version": 7,
    "library": { "type": "user", "id": 0 },
    "data": data,
  }
  {
    "successful": { "0": obj },
    "success": { "0": key },
    "failed": {},
    "unchanged": {},
  }
}

///|
// These independent servers deliberately advertise the same instance
// for the cross-port test. Isolate exact request traces from other tests.
let creation_fixture_lock : @async.Mutex = @async.Mutex()

///|
async fn create_service(
  submit : async (@http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[String], Array[String], Array[Json]) -> Unit,
  remember~ : Bool = true,
  nested~ : Bool = false,
  id~ : String = "writer",
  key~ : String = "ABCD6789",
  discovered_id~ : () -> String = () => id,
  active_key~ : () -> String = () => key,
  write_paths~ : Array[String] = ["/api/users/0/items"],
  version_condition~ : String? = None,
  get? : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
) -> Unit {
  if !nested {
    creation_fixture_lock.acquire()
  }
  defer (if !nested { creation_fixture_lock.release() })
  let server = if version_condition is Some(_) {
    @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  } else {
    listen_loopback_http()
  }
  let paths = []
  let tokens = []
  let payloads = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        paths.push(req.path)
        for
          name in [
            "Authorization", "Cookie", "If-Modified-Since-Version", "If-None-Match",
            "If-Match", "If-Modified-Since", "If-Unmodified-Since", "If-Range", "Proxy-Authorization",
          ] {
          assert_true(req.headers.get(name) is None)
        }
        if req.path == "/api/" {
          assert_eq(req.headers.get("Zotero-Server-ID"), None)
        } else {
          assert_eq(req.headers.get("Zotero-Server-ID"), Some(id))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        }
        if req.meth is Post && write_paths.contains(req.path) {
          assert_eq(
            req.headers.get("If-Unmodified-Since-Version"),
            version_condition,
          )
          assert_true(req.headers.get("Zotero-API-Key") == Some(active_key()))
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          let bytes = conn.read_all()
          assert_eq(
            req.headers.get("Content-Length"),
            Some(bytes.length().to_string()),
          )
          let token = req.headers.get("Zotero-Write-Token").unwrap_or("")
          assert_true(
            token.length() >= 5 &&
            token.length() <= 32 &&
            token.iter().all(c => c is ('0'..<='9' | 'a'..<='z' | 'A'..<='Z')),
          )
          tokens.push(token)
          payloads.push(@json.parse(@utf8.decode(bytes)))
          submit(conn)
        } else {
          assert_true(req.headers.get("If-Unmodified-Since-Version") is None)
          assert_true(
            req.headers.get("Zotero-API-Key") is None &&
            req.headers.get("Zotero-Write-Token") is None,
          )
          if req.path == "/api/local/authorize" {
            assert_true(req.meth is Post)
            ignore(conn.read_all())
            conn.send_response(200, "Grant", extra_headers={
              "Zotero-Server-ID": id,
            })
            let auth : Json = { "key": active_key(), "remember": remember }
            conn.write(@utf8.encode(auth.stringify()))
          } else {
            assert_true(req.meth is Get)
            assert_eq(conn.read_all(), b"")
            if req.path == "/api/" {
              conn.send_response(200, "Root", extra_headers={
                "X-Zotero-Version": "10.0.11",
                "Zotero-Server-ID": discovered_id(),
                "Zotero-API-Version": "3",
                "Zotero-Schema-Version": "44",
              })
            } else if get is Some(read) {
              read(req, conn)
            } else {
              assert_eq(req.path, "/api/users/0/items/ABCD2345")
              book(req, conn)
            }
          }
        }
        conn.end_response()
      })
    }
    run(
      @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
      paths,
      tokens,
      payloads,
    )
  }
}

///|
async fn send_created(conn : @http.ServerConnection, doc : Json) -> Unit {
  conn.send_response(200, "Created", extra_headers={
    "Zotero-Server-ID": "writer",
    "Last-Modified-Version": "12",
  })
  conn.write(@utf8.encode(doc.stringify()))
}

///|
async test "create op submits one immutable new child with independent tokens" {
  create_service(conn => send_created(conn, created_document(parent=true)), (
    client,
    paths,
    tokens,
    payloads,
  ) => {
    let items = client.personal_library().items()
    let draft = @zotctl.NewItem::note(
      Text("读 & 写"),
      parent=@zotctl.ItemKey::parse("ABCD2345"),
    )
    let first = items.create(draft)
    assert_true(first.outcome() is None && paths.is_empty())
    let grant = client.authorize("Example")
    paths.clear()
    for op in [first, items.create(draft)] {
      let result = op.submit(grant)
      assert_true(result is Created(k, v) && k.0 == "EFGH2345" && v.0 == 7L)
      assert_true(op.outcome() is Some(Created(_, _)))
      assert_eq(paths, [
        "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
      ])
      paths.clear()
      assert_eq(
        payloads.pop(),
        Some([
          {
            "itemType": "note",
            "parentItem": "ABCD2345",
            "note": "<p>读 &amp; 写</p>",
          },
        ]),
      )
    }
    assert_true(tokens.length() == 2 && tokens[0] != tokens[1])
  })
}

///|
async fn refused(
  op : @zotctl.CreateOperation,
  grant : @zotctl.Authorization,
) -> @zotctl.Failure {
  try op.submit(grant) catch {
    @zotctl.ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("unexpected submission")
  }
}

///|
async test "create op remembers dispatch and scopes an authorization to its service" {
  create_service(
    conn => send_created(conn, created_document()),
    (client, paths, tokens, payloads) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(Html("<p>独立</p>"))
      let grant = client.authorize("Example")
      let op = items.create(draft)
      paths.clear()
      assert_true(op.submit(grant) is Created(_, _))
      assert_eq(paths, ["/api/", "/api/users/0/items"])
      assert_eq(
        payloads.get(0),
        Some([{ "itemType": "note", "note": "<p>独立</p>" }]),
      )
      assert_true(refused(op, grant).reason is InputError)
      assert_true(refused(items.create(draft), grant).reason is AuthRequired)
      create_service(
        conn => send_created(conn, created_document()),
        (other, _, _, _) => {
          let foreign = other.authorize("Example")
          assert_true(
            refused(items.create(draft), foreign).reason is InstanceChanged,
          )
        },
        nested=true,
      )
      assert_eq(tokens.length(), 1)
    },
    remember=false,
  )
}

///|
async test "create op preserves explicit batch and request failures" {
  create_service(
    conn => {
      send_created(conn, {
        "successful": {},
        "success": {},
        "unchanged": {},
        "failed": { "0": { "key": "", "code": 400, "message": "ABCD6789" } },
      })
    },
    (client, _, tokens, _) => {
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(Text("draft"))
      let grant = client.authorize("Example")
      let op = items.create(draft)
      assert_true(op.submit(grant) is Failed(400))
      assert_true(op.outcome() is Some(Failed(400)))
      assert_true(refused(items.create(draft), grant).reason is AuthRequired)
      assert_eq(tokens.length(), 1)
    },
    remember=false,
  )
  for status in [401, 403, 501, 400, 429] {
    create_service(
      conn => {
        conn.send_response(status, "Rejected", extra_headers={
          "Retry-After": "32",
        })
      },
      (client, _, tokens, _) => {
        let op = client
          .personal_library()
          .items()
          .create(@zotctl.NewItem::note(Text("draft")))
        let grant = client.authorize("Example")
        let f = refused(op, grant)
        assert_eq(f.operation, "items.create")
        assert_eq(f.http_status, Some(status))
        assert_true(
          match status {
            401 => f.reason is AuthRequired
            403 => f.reason is ReadOnly
            501 => f.reason is UnsupportedVersion
            429 => f.reason is HttpError && f.retry_after_seconds == Some(32N)
            _ => f.reason is HttpError
          },
        )
        assert_true(
          op.outcome() is Some(Rejected(r)) && r.http_status == Some(status),
        )
        assert_true(refused(op, grant).reason is InputError)
        assert_eq(tokens.length(), 1)
      },
    )
  }
}

///|
async test "create op never confirms contradictory or reflected success" {
  let valid = created_document().stringify()
  let user_library = "\"library\":{\"type\":\"user\",\"id\":0}"
  let group_library = "\"library\":{\"type\":\"group\",\"id\":7}"
  for
    (before, after) in [
      ("EFGH2345", "ABCD6789"),
      ("\"success\"", "\"other\""),
      ("\"note\":\"normalized\"", "\"note\":false"),
      ("\"note\":\"normalized\"", "\"note\":\"N\",\"deleted\":true"),
      ("\"note\":\"normalized\"", "\"note\":\"N\",\"parentItem\":\"ABCD2345\""),
      (user_library, group_library),
      ("\"0\"", "\"1\""),
      ("\"version\":7", "\"version\":7,\"version\":8"),
      ("\"failed\":{}", "\"failed\":{\"0\":{}}"),
      ("\"unchanged\":{}", "\"unchanged\":{\"1\":\"ABCD6789\"}"),
      ("\"note\"", "\"book\""),
    ] {
    let raw = valid.replace_all(old=before, new=after)
    create_service(
      conn => {
        conn.send_response(200, "OK", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": "12",
        })
        conn.write(@utf8.encode(raw))
      },
      (client, _, tokens, _) => {
        let draft = @zotctl.NewItem::note(Text("secret"))
        let op = client.personal_library().items().create(draft)
        let grant = client.authorize("Example")
        guard op.submit(grant) is Unknown(info) else {
          fail("expected uncertainty")
        }
        assert_eq(info.index, 0)
        assert_true(info.library is Personal && info.server_id.0 == "writer")
        assert_true(info.failure.reason is InvalidResponse)
        assert_eq(info.failure.http_status, Some(200))
        assert_eq(info.failure.operation, "items.create")
        assert_false(info.response_keys.iter().any(k => k.0 == "ABCD6789"))
        if after == group_library {
          assert_true(valid.contains(user_library))
          assert_eq(info.response_keys.map(k => k.0), ["EFGH2345"])
        }
        if after == "\"other\"" {
          assert_eq(info.response_keys.map(k => k.0), ["EFGH2345"])
          info.response_keys.clear()
          assert_true(
            op.outcome() is Some(Unknown(u)) && u.response_keys.length() == 1,
          )
        }
        assert_true(refused(op, grant).reason is InputError)
        assert_eq(tokens.length(), 1)
      },
      get=(_, conn) => conn.send_response(403, "Denied"),
    )
  }
}

///|
fn candidate(
  key : String,
  parent~ : String = "ABCD2345",
  html~ : String = "<p>draft</p>",
) -> Json {
  {
    "key": key,
    "version": 1,
    "library": { "type": "user", "id": 0 },
    "data": { "itemType": "note", "note": html, "parentItem": parent },
  }
}

///|
async test "create op reconciles only same parent and content without inferring success" {
  for
    mode in [
      "complete", "error", "changed", "empty", "single", "none", "total", "anonymous",
      "group",
    ] {
    create_service(
      conn => {
        let report = created_document(parent=true)
        guard report is Object(fields) else { fail("fixture") }
        fields.remove("success")
        send_created(conn, report)
      },
      (client, paths, tokens, _) => {
        let grant = client.authorize("Example")
        let draft = @zotctl.NewItem::note(
          Text("draft"),
          parent=@zotctl.ItemKey::parse("ABCD2345"),
        )
        let op = client.personal_library().items().create(draft)
        paths.clear()
        guard op.submit(grant) is Unknown(u) else { fail("ambiguous") }
        assert_eq(u.response_keys.map(k => k.0), ["EFGH2345"])
        assert_true(
          u.parent is Some(k) &&
          k.0 == "ABCD2345" &&
          u.parent_version is Some(v) &&
          v.0 == 7L,
        )
        assert_eq(u.checked_complete, mode is ("complete" | "single" | "none"))
        let expected = match mode {
          "complete" | "changed" | "total" => ["AAAA2345", "BBBB2345"]
          "none" => []
          _ => ["AAAA2345"]
        }
        assert_eq(u.candidates.map(k => k.0), expected)
        u.candidates.clear()
        assert_true(
          op.outcome() is Some(Unknown(saved)) &&
          saved.candidates.map(k => k.0) == expected,
        )
        assert_eq(tokens.length(), 1)
        assert_eq(paths.get(3), Some("/api/"))
        assert_eq(
          paths.length(),
          if mode is ("single" | "none") {
            5
          } else {
            6
          },
        )
      },
      get=(req, conn) => {
        if req.path == "/api/users/0/items/ABCD2345" {
          return book(req, conn)
        }
        let first = req.path.contains("start=0")
        if !first && mode == "error" {
          return conn.send_response(403, "Blocked")
        }
        let total = if mode == "none" {
          "0"
        } else if mode == "single" {
          "1"
        } else if !first && mode == "total" {
          "8"
        } else {
          "6"
        }
        let h : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "writer",
          "Total-Results": total,
          "Last-Modified-Version": if !first && mode == "changed" {
            "13"
          } else {
            "12"
          },
        }
        if !first && mode == "anonymous" {
          h.remove("Zotero-Server-ID")
        }
        conn.send_response(200, "Page", extra_headers=h)
        let data : Json = if mode == "none" || (!first && mode == "empty") {
          []
        } else if first {
          [candidate("AAAA2345")]
        } else if mode == "group" {
          assert_true(req.path.contains("start=1"))
          let matching = candidate("BBBB2345")
          guard matching is Object(fields) else { fail("candidate fixture") }
          fields["library"] = { "type": "group", "id": 7 }
          [matching]
        } else {
          assert_true(req.path.contains("start=1"))
          [
            candidate("AAAA2345"),
            candidate("BBBB2345"),
            candidate("CCCC2345", parent="ZZZZ2345"),
            candidate("DDDD2345", html="other"),
            candidate("ABCD6789"),
          ]
        }
        conn.write(@utf8.encode(data.stringify()))
      },
    )
  }
}

///|
async test "create op separates uncertain statuses from foreign responses and cooldowns" {
  for
    (code, id, delay, lookup) in [
      (412, "writer", "0", true),
      (412, "", "0", true),
      (302, "writer", "0", true),
      (503, "writer", "0", true),
      (503, "writer", "31", false),
      (503, "other", "31", false),
      (401, "other", "0", false),
      (200, "", "0", true),
      (200, "   ", "0", true),
      (200, "absent", "0", true),
      (200, "other", "0", false),
      (204, "writer", "0", true),
    ] {
    create_service(
      conn => {
        let h : Map[@http.CaseInsensitiveString, String] = {
          "Location": "/secret/ABCD6789",
          "Retry-After": delay,
          "Last-Modified-Version": "7",
        }
        if id != "absent" {
          h["Zotero-Server-ID"] = id
        }
        conn.send_response(code, "Response", extra_headers=h)
        if code == 200 {
          conn.write(@utf8.encode(created_document().stringify()))
        }
      },
      (client, paths, tokens, _) => {
        let op = client
          .personal_library()
          .items()
          .create(@zotctl.NewItem::note(Text("draft")))
        let grant = client.authorize("Example")
        paths.clear()
        guard op.submit(grant) is Unknown(u) else { fail("unexpected status") }
        assert_eq(u.failure.http_status, Some(code))
        assert_eq(
          u.failure.retry_after_seconds,
          if code == 503 && id == "writer" {
            Some(if delay == "0" { 0N } else { 31N })
          } else {
            None
          },
        )
        assert_true(u.response_keys.is_empty() && !u.checked_complete)
        assert_eq(paths.length(), if lookup { 4 } else { 2 })
        assert_eq(tokens.length(), 1)
        if id == "other" {
          assert_true(u.failure.reason is InstanceChanged)
          ignore(client.server_info())
        }
      },
      get=(req, conn) => {
        assert_true(req.path.has_prefix("/api/users/0/items?"))
        conn.send_response(403, "Denied")
      },
    )
  }
}

///|
async test "create op keeps uncertain dispatch on response loss" {
  create_service(
    conn => {
      conn.send_response(200, "Partial", extra_headers={
        "Zotero-Server-ID": "writer",
        "Content-Length": "999",
      })
      conn.write(b"partial")
      conn.flush_partial_data()
      conn.close()
    },
    (client, _, tokens, _) => {
      let grant = client.authorize("Example")
      let op = client
        .personal_library()
        .items()
        .create(@zotctl.NewItem::note(Text("draft")))
      guard op.submit(grant) is Unknown(u) else {
        fail("expected dropped reply")
      }
      assert_true(u.failure.reason is Connection)
      assert_eq(u.failure.http_status, Some(200))
      assert_true(refused(op, grant).reason is InputError)
      assert_eq(tokens.length(), 1)
    },
    get=(_, conn) => conn.send_response(403, "Denied"),
  )
}

///|
async test "create op failed parent preflight never spends permission" {
  let mut missing = true
  create_service(
    conn => send_created(conn, created_document()),
    (client, _, tokens, _) => {
      let grant = client.authorize("Example")
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(
        Text("draft"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let op = items.create(draft)
      assert_true(refused(op, grant).reason is NotFound)
      missing = false
      assert_true(refused(op, grant).reason is InputError)
      assert_true(op.outcome() is None && tokens.is_empty())
      assert_true(
        items.create(@zotctl.NewItem::note(Text("draft"))).submit(grant)
        is Created(_, _),
      )
      assert_eq(tokens.length(), 1)
    },
    remember=false,
    get=(_, conn) => {
      if missing {
        return conn.send_response(404, "Gone")
      }
      conn.send_response(200, "Note", extra_headers={
        "Last-Modified-Version": "1",
      })
      conn.write(
        @utf8.encode(candidate("ABCD2345", parent="EFGH2345").stringify()),
      )
    },
  )
}
