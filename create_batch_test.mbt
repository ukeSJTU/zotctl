///|
test "create_batch validates size without I/O" {
  let items = @zotctl.Client::new(base_url="http://127.0.0.1:1/api/")
    .personal_library()
    .items()
  let draft = @zotctl.NewItem::note(Text("draft"))
  for size in [0, 51] {
    try items.create_batch(Array::make(size, draft)) catch {
      @zotctl.ClientError(f) => {
        assert_true(f.reason is InputError && f.item_key is None)
        assert_eq(f.operation, "items.create_batch")
      }
    } noraise {
      _ => fail("expected invalid batch size")
    }
  }
  for size in [1, 50] {
    assert_true(items.create_batch(Array::make(size, draft)).outcomes() is None)
  }
}

///|
fn batch_created_note(
  key : String,
  parent : String?,
  note~ : String = "normalized",
) -> Json {
  let data : Map[String, Json] = { "itemType": "note", "note": note }
  if parent is Some(p) {
    data["parentItem"] = Json::string(p)
  }
  {
    "key": key,
    "version": 7,
    "library": { "type": "user", "id": 0 },
    "data": Json::object(data),
  }
}

///|
fn batch_fixture_key(index : Int32) -> String {
  "ABCDEF" + (index / 8 + 2).to_string() + (index % 8 + 2).to_string()
}

///|
fn batch_report(count : Int32) -> Json {
  let objects : Map[String, Json] = Map([])
  let keys : Map[String, Json] = Map([])
  for i in 0..<count {
    let key = batch_fixture_key(i)
    objects[i.to_string()] = batch_created_note(key, None)
    keys[i.to_string()] = Json::string(key)
  }
  {
    "successful": Json::object(objects),
    "success": Json::object(keys),
    "failed": {},
    "unchanged": {},
  }
}

///|
async fn batch_parent(
  conn : @http.ServerConnection,
  key : String,
  deleted~ : Bool = false,
) -> Unit {
  conn.send_response(200, "Synthetic", extra_headers={
    "Last-Modified-Version": "7",
  })
  let doc : Json = {
    "key": key,
    "version": 7,
    "library": { "type": "user", "id": 0 },
    "data": { "itemType": "book", "title": "Synthetic", "deleted": deleted },
  }
  conn.write(@utf8.encode(doc.stringify()))
}

///|
async test "create_batch sends an immutable ordered array once with per-operation tokens" {
  let mut report = batch_report(1)
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, payloads) => {
      let draft = @zotctl.NewItem::note(Text("读 & 写"))
      let items = client.personal_library().items()
      let grant = client.authorize("Batch fixture")
      for size in [1, 50] {
        report = batch_report(size)
        paths.clear()
        let input = Array::make(size, draft)
        let op = items.create_batch(input)
        input[0] = @zotctl.NewItem::note(Text("replacement"))
        input.push(input[0])
        assert_true(paths.is_empty())
        let results = op.submit(grant)
        assert_eq(results.length(), size)
        assert_true(
          results[0] is Created(key, v) && key.0 == "ABCDEF22" && v.0 == 7L,
        )
        assert_true(results.iter().all(out => out is Created(_, _)))
        assert_eq(paths, ["/api/", "/api/users/0/items"])
        let expected : Array[Json] = Array::make(size, {
          "itemType": "note",
          "note": "<p>读 &amp; 写</p>",
        })
        assert_eq(payloads.pop(), Some(Json::array(expected)))
      }
      assert_eq(tokens.length(), 2)
      assert_true(tokens[0] != tokens[1])
      paths.clear()
      report = {
        "successful": {
          "2": batch_created_note("EFGH2345", Some("BCDE2345")),
          "0": batch_created_note("DEFG2345", None),
          "1": batch_created_note("FGHJ2345", Some("ABCD2345")),
        },
        "success": { "1": "FGHJ2345", "2": "EFGH2345", "0": "DEFG2345" },
        "failed": {},
        "unchanged": {},
      }
      let children = [
        draft,
        @zotctl.NewItem::note(
          Html("child"),
          parent=@zotctl.ItemKey::parse("ABCD2345"),
        ),
        @zotctl.NewItem::note(
          Html("child"),
          parent=@zotctl.ItemKey::parse("BCDE2345"),
        ),
      ]
      let result = items.create_batch(children).submit(grant)
      assert_true(
        result is [Created(a, _), Created(b, _), Created(c, _)] &&
        a.0 == "DEFG2345" &&
        b.0 == "FGHJ2345" &&
        c.0 == "EFGH2345",
      )
      assert_eq(
        payloads.pop(),
        Some([
          { "itemType": "note", "note": "<p>读 &amp; 写</p>" },
          { "itemType": "note", "note": "child", "parentItem": "ABCD2345" },
          { "itemType": "note", "note": "child", "parentItem": "BCDE2345" },
        ]),
      )
      assert_eq(paths, [
        "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/BCDE2345", "/api/users/0/items",
      ])
    },
    get=(req, conn) => batch_parent(conn, req.path[19:].to_owned()),
  )
}

///|
async fn batch_scan_empty(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  assert_true(req.path.has_prefix("/api/users/0/items?start=0&limit=100&"))
  conn.send_response(200, "Synthetic", extra_headers={
    "Zotero-Server-ID": "writer",
    "Last-Modified-Version": "12",
    "Total-Results": "0",
  })
  conn.write(b"[]")
}

///|
async test "create_batch isolates per-position contradictions and suppresses shared success keys" {
  let report : Json = {
    "successful": {
      "10": batch_created_note("BCDE2345", None),
      "0": batch_created_note("CDEF2345", None),
      "3": batch_created_note("DEFG2345", None),
      "4": batch_created_note("ABCD6789", None),
      "5": batch_created_note("EFGH2345", Some("ABCD2345")),
      "7": batch_created_note("FGHJ2345", None),
      "8": {
        "key": "GHJK2345",
        "version": 7,
        "library": { "type": "group", "id": 1 },
        "data": { "itemType": "note", "note": "x" },
      },
    },
    "success": {
      "0": "CDEF2345",
      "9": "DEFG2345",
      "10": "BCDE2345",
      "3": "DEFG2345",
      "4": "ABCD6789",
      "5": "EFGH2345",
      "7": "FGHJ2345",
      "8": "HJKL2345",
    },
    "failed": {
      "1": { "key": "", "message": "ABCD6789", "code": 412 },
      "6": { "key": "", "message": "server text", "code": 400.5 },
      "7": { "key": "", "message": "server text", "code": 599 },
      "11": { "key": "", "message": "server text", "code": 599 },
    },
    "unchanged": { "2": "JKLM2345" },
  }
  create_service(
    conn => send_created(conn, report),
    (client, _, _, _) => {
      let grant = client.authorize("Fixture")
      let draft = @zotctl.NewItem::note(Text("draft"))
      let op = client
        .personal_library()
        .items()
        .create_batch(Array::make(12, draft))
      let results = op.submit(grant)
      assert_true(results[0] is Created(k, _) && k.0 == "CDEF2345")
      assert_true(results[1] is Failed(412))
      assert_true(results[10] is Created(k, _) && k.0 == "BCDE2345")
      assert_true(results[11] is Failed(599))
      for i in 2..<10 {
        guard results[i] is Unknown(u) else { fail("expected unknown at \{i}") }
        assert_eq(u.index, i)
        assert_true(
          u.failure.reason is InvalidResponse &&
          u.failure.http_status == Some(200),
        )
        match i {
          3 => assert_eq(u.response_keys.map(k => k.0), ["DEFG2345"])
          8 =>
            assert_eq(u.response_keys.map(k => k.0), ["GHJK2345", "HJKL2345"])
          4 => assert_true(u.response_keys.is_empty())
          9 => assert_eq(u.response_keys.map(k => k.0), ["DEFG2345"])
          _ => ()
        }
      }
      guard results[8] is Unknown(u) else { fail("expected unknown") }
      u.response_keys.clear()
      results.clear()
      guard op.outcomes().unwrap()[8] is Unknown(saved) else {
        fail("expected retained evidence")
      }
      assert_eq(saved.response_keys.map(k => k.0), ["GHJK2345", "HJKL2345"])
    },
    get=batch_scan_empty,
  )
}

///|
async test "create_batch rejects the whole report for invalid index, map, encoding, JSON, or version" {
  let good = batch_report(1).stringify()
  for
    (body, version, keep_key) in [
      (
        @utf8.encode(
          good.replace(
            old="\"unchanged\":{}",
            new="\"unchanged\":{\"00\":\"ABCD2345\"}",
          ),
        ),
        "12",
        true,
      ),
      (
        @utf8.encode(
          good.replace(old="\"failed\":{}", new="\"failed\":{\"1\":null}"),
        ),
        "12",
        true,
      ),
      (
        @utf8.encode(good.replace(old="\"failed\":{}", new="\"failed\":[]")),
        "12",
        true,
      ),
      (
        @utf8.encode(
          good.replace(
            old="\"failed\":{}",
            new="\"failed\":{\"0\":null,\"0\":null}",
          ),
        ),
        "12",
        false,
      ),
      (@utf8.encode(good), "-1", true),
      (@utf8.encode(good), "9223372036854775808", true),
      (
        b"{\"successful\":{\"0\":{\"key\":\"ABCDEF22\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"\xff\"}}},\"success\":{\"0\":\"ABCDEF22\"},\"failed\":{},\"unchanged\":{}}",
        "12", false,
      ),
    ] {
    create_service(
      conn => {
        conn.send_response(200, "Fixture", extra_headers={
          "Zotero-Server-ID": "writer",
          "Last-Modified-Version": version,
        })
        conn.write(body)
      },
      (client, _, _, _) => {
        let grant = client.authorize("Fixture")
        let op = client
          .personal_library()
          .items()
          .create_batch([@zotctl.NewItem::note(Text("draft"))])
        guard op.submit(grant) is [Unknown(u)] else {
          fail("expected whole report unknown")
        }
        assert_true(
          u.failure.reason is InvalidResponse &&
          u.failure.http_status == Some(200),
        )
        assert_eq(
          u.response_keys.map(k => k.0),
          if keep_key {
            ["ABCDEF22"]
          } else {
            []
          },
        )
      },
      get=batch_scan_empty,
    )
  }
}

///|
async fn batch_error(
  op : @zotctl.CreateBatchOperation,
  grant : @zotctl.Authorization,
) -> @zotctl.Failure {
  try op.submit(grant) catch {
    @zotctl.ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected batch error")
  }
}

///|
async test "create_batch honors response identity before status and sanitizes entire-request rejections" {
  for
    (code, id, delay, rejected) in [
      (401, "other", "31", false),
      (429, "other", "31", false),
      (503, "other", "31", false),
      (200, "other", "0", false),
      (401, "", "0", true),
      (401, "writer", "0", true),
      (403, "writer", "0", true),
      (501, "writer", "0", true),
      (404, "writer", "0", true),
      (429, "writer", "31", true),
      (412, "writer", "0", false),
      (412, "", "0", false),
      (503, "writer", "0", false),
      (503, "writer", "31", false),
      (200, "", "0", false),
      (200, " ", "0", false),
      (204, "writer", "0", false),
    ] {
    fn expected(reason : @zotctl.Reason) -> Bool {
      if id == "other" {
        return reason is InstanceChanged
      }
      match code {
        200..<300 => reason is InvalidResponse
        401 => reason is AuthRequired
        403 => reason is ReadOnly
        501 => reason is UnsupportedVersion
        _ => reason is HttpError
      }
    }
    create_service(
      conn => {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Retry-After": delay,
          "Last-Modified-Version": "12",
        }
        if id != "" {
          headers["Zotero-Server-ID"] = id
        }
        conn.send_response(code, "ABCD6789", extra_headers=headers)
        if code == 200 {
          conn.write(@utf8.encode(batch_report(2).stringify()))
        }
      },
      (client, paths, _, _) => {
        let grant = client.authorize("Fixture")
        paths.clear()
        let items = client.personal_library().items()
        let op = items.create_batch(
          Array::make(2, @zotctl.NewItem::note(Text("draft"))),
        )
        if rejected {
          let error = batch_error(op, grant)
          assert_true(expected(error.reason) && error.http_status == Some(code))
          assert_true(error.item_key is None)
          assert_eq(
            error.retry_after_seconds,
            if code == 429 {
              Some(31N)
            } else {
              None
            },
          )
          let results = op.outcomes().unwrap()
          assert_eq(results.length(), 2)
          assert_true(
            results
            .iter()
            .all(out => {
              out is Rejected(f) &&
              expected(f.reason) &&
              f.http_status == Some(code)
            }),
          )
        } else {
          let results = op.submit(grant)
          assert_eq(results.length(), 2)
          for result in results {
            guard result is Unknown(u) else { fail("expected unknown") }
            assert_true(
              expected(u.failure.reason) && u.failure.http_status == Some(code),
            )
            assert_true(
              u.failure.item_key is None && u.response_keys.is_empty(),
            )
            assert_eq(
              u.failure.retry_after_seconds,
              if code == 503 && id == "writer" {
                Some(if delay == "31" { 31N } else { 0N })
              } else {
                None
              },
            )
          }
        }
        assert_true(batch_error(op, grant).reason is InputError)
        assert_eq(
          paths.iter().filter(path => path == "/api/users/0/items").count(),
          1,
        )
        if rejected || id == "other" || delay == "31" {
          assert_eq(paths, ["/api/", "/api/users/0/items"])
        } else {
          assert_eq(paths.length(), 4)
          assert_eq(paths[2], "/api/")
          assert_true(paths[3].has_prefix("/api/users/0/items?"))
        }
        if delay == "31" {
          if id == "writer" {
            let next = items.create_batch(
              Array::make(1, @zotctl.NewItem::note(Text("draft"))),
            )
            assert_true(batch_error(next, grant).reason is HttpError)
            assert_eq(paths.length(), 2)
          } else {
            ignore(client.server_info())
            assert_eq(paths.length(), 3)
          }
        }
      },
      get=batch_scan_empty,
    )
  }
}

///|
async test "create_batch rejects a key-shaped grant matching the second parent before any I/O" {
  create_service(
    conn => send_created(conn, batch_report(1)),
    (client, paths, _, _) => {
      let grant = client.authorize("Fixture")
      paths.clear()
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(Text("draft"))
      let op = items.create_batch([
        @zotctl.NewItem::note(
          Text("draft"),
          parent=@zotctl.ItemKey::parse("ABCD2345"),
        ),
        @zotctl.NewItem::note(
          Text("draft"),
          parent=@zotctl.ItemKey::parse("ABCD6789"),
        ),
      ])
      let failure = batch_error(op, grant)
      assert_true(
        failure.reason is InputError &&
        failure.item_key is None &&
        failure.http_status is None,
      )
      assert_true(op.outcomes() is None && paths.is_empty())
      assert_true(items.create_batch([draft]).submit(grant) is [Created(_, _)])
    },
    remember=false,
  )
}

///|
async test "create_batch checks distinct parents in first-seen order without consuming permission on failure" {
  for deleted in [false, true] {
    let mut valid = false
    let report : Json = {
      "successful": {},
      "success": {},
      "unchanged": {},
      "failed": { "0": { "key": "", "message": "synthetic", "code": 400 } },
    }
    create_service(
      conn => send_created(conn, report),
      (client, paths, _, payloads) => {
        let grant = client.authorize("Fixture")
        paths.clear()
        let items = client.personal_library().items()
        let a = @zotctl.NewItem::note(
          Text("A"),
          parent=@zotctl.ItemKey::parse("ABCD2345"),
        )
        let b = @zotctl.NewItem::note(
          Text("B"),
          parent=@zotctl.ItemKey::parse("BCDE2345"),
        )
        let op = items.create_batch([a, b, a])
        let f = batch_error(op, grant)
        assert_true(
          if deleted {
            f.reason is InputError
          } else {
            f.reason is NotFound
          },
        )
        assert_true(f.item_key is Some(k) && k.0 == "BCDE2345")
        assert_eq(paths, [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/BCDE2345",
        ])
        assert_true(op.outcomes() is None && payloads.is_empty())
        valid = true
        paths.clear()
        assert_true(op.submit(grant)[0] is Failed(400))
        assert_eq(paths[:4].to_owned(), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/BCDE2345",
          "/api/users/0/items",
        ])
        assert_eq(payloads.length(), 1)
      },
      remember=false,
      get=(req, conn) => {
        if req.path.contains("?") {
          return batch_scan_empty(req, conn)
        }
        let key = req.path[19:].to_owned()
        if key == "BCDE2345" && !valid {
          if deleted {
            batch_parent(conn, key, deleted=true)
          } else {
            conn.send_response(404, "Not found")
          }
        } else {
          batch_parent(conn, key)
        }
      },
    )
  }
}

///|
async test "create_batch retains uncertain dispatch and checks once after a truncated reply" {
  create_service(
    conn => {
      conn.send_response(200, "Incomplete", extra_headers={
        "Zotero-Server-ID": "writer",
        "Content-Length": "999",
      })
      conn.write(b"{\"success\":{\"0\":\"EFGH2345\"}}")
      conn.flush_partial_data()
      conn.close()
    },
    (client, paths, tokens, _) => {
      let grant = client.authorize("Fixture")
      paths.clear()
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(Text("draft"))
      let op = items.create_batch([draft, draft])
      guard op.submit(grant) is [Unknown(first), Unknown(second)] else {
        fail("expected transport uncertainty")
      }
      for u in [first, second] {
        assert_true(
          u.failure.reason is Connection && u.failure.http_status == Some(200),
        )
        assert_true(u.response_keys.is_empty() && u.checked_complete)
      }
      assert_true(batch_error(op, grant).reason is InputError)
      assert_true(
        batch_error(items.create_batch([draft]), grant).reason is AuthRequired,
      )
      assert_eq(tokens.length(), 1)
      assert_eq(paths.length(), 4)
    },
    remember=false,
    get=batch_scan_empty,
  )
}

///|
async test "create_batch does not send a grant to a different loopback service advertising the same identity" {
  create_service(
    conn => send_created(conn, batch_report(1)),
    (client, _, _, _) => {
      let grant = client.authorize("Fixture")
      let draft = @zotctl.NewItem::note(Text("draft"))
      create_service(
        conn => send_created(conn, batch_report(1)),
        (other, paths, _, _) => {
          let op = other.personal_library().items().create_batch([draft])
          assert_true(batch_error(op, grant).reason is InstanceChanged)
          assert_true(op.outcomes() is None && paths.is_empty())
        },
        nested=true,
      )
      assert_true(
        client.personal_library().items().create_batch([draft]).submit(grant)
        is [Created(_, _)],
      )
    },
    remember=false,
  )
}

///|
async test "create_batch refuses an authorization instance equal to its credential without preflight" {
  let id = "ABCD2345"
  create_service(
    conn => {
      conn.send_response(200, "Fixture", extra_headers={
        "Zotero-Server-ID": id,
        "Last-Modified-Version": "12",
      })
      conn.write(@utf8.encode(created_document().stringify()))
    },
    (client, paths, tokens, _) => {
      let grant = client.authorize("Fixture")
      paths.clear()
      let items = client.personal_library().items()
      let draft = @zotctl.NewItem::note(Text("draft"))
      let batch = items.create_batch([draft, draft])
      let failure = batch_error(batch, grant)
      assert_true(failure.reason is InputError && failure.item_key is None)
      assert_true(
        batch.outcomes() is None && paths.is_empty() && tokens.is_empty(),
      )
      assert_true(items.create(draft).submit(grant) is Created(_, _))
      assert_eq(paths, ["/api/", "/api/users/0/items"])
      assert_eq(tokens.length(), 1)
    },
    remember=false,
    id~,
    key=id,
  )
}
