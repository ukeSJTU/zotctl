///|
async test "create_batch scans unknown positions together and matches each parent independently" {
  let report : Json = {
    "successful": { "0": batch_created_note("AAAA2345", Some("ABCD2345")) },
    "success": { "0": "AAAA2345", "1": "QQQQ2345" },
    "failed": { "4": { "key": "", "message": "fixture", "code": 400 } },
    "unchanged": {},
  }
  create_service(
    conn => send_created(conn, report),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Fixture")
      paths.clear()
      let a = @zotctl.NewItem::note(
        Text("body"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let b = @zotctl.NewItem::note(
        Text("body"),
        parent=@zotctl.ItemKey::parse("BCDE2345"),
      )
      let op = client.personal_library().items().create_batch([a, a, b, a, a])
      let results = op.submit(grant)
      guard results
        is [
          Created(k, _),
          Unknown(one),
          Unknown(two),
          Unknown(duplicate),
          Failed(400),
        ] &&
        k.0 == "AAAA2345" else {
        fail("invalid mixed result")
      }
      for u in [one, two, duplicate] {
        assert_true(
          u.server_id.0 == "writer" &&
          u.library is Personal &&
          u.parent_version is Some(v) &&
          v.0 == 7L,
        )
        assert_true(
          u.failure.reason is InvalidResponse &&
          u.failure.http_status == Some(200),
        )
        assert_true(u.checked_complete)
      }
      assert_true(one.index == 1 && two.index == 2 && duplicate.index == 3)
      assert_true(
        one.parent is Some(k) &&
        k.0 == "ABCD2345" &&
        two.parent is Some(k) &&
        k.0 == "BCDE2345",
      )
      assert_eq(one.response_keys.map(k => k.0), ["QQQQ2345"])
      let matching_a = ["BBBB2345"]
      assert_eq(one.candidates.map(k => k.0), matching_a)
      assert_eq(duplicate.candidates.map(k => k.0), matching_a)
      assert_eq(two.candidates.map(k => k.0), ["CCCC2345"])
      one.candidates.clear()
      results.clear()
      guard op.outcomes().unwrap() is [Created(_, _), Unknown(saved), ..] else {
        fail("lost mixed result")
      }
      assert_eq(saved.candidates.map(k => k.0), matching_a)
      assert_eq(tokens.length(), 1)
      assert_eq(paths.length(), 7)
      assert_true(
        paths[4] == "/api/" &&
        paths[5].contains("start=0") &&
        paths[6].contains("start="),
      )
    },
    get=(req, conn) => {
      if !req.path.contains("?") {
        return batch_parent(conn, req.path[19:].to_owned())
      }
      let first = req.path.contains("start=0")
      let entries : Array[Json] = if first {
        [
          batch_created_note("AAAA2345", Some("ABCD2345"), note="<p>body</p>"),
          batch_created_note("BBBB2345", Some("ABCD2345"), note="<p>body</p>"),
        ]
      } else {
        assert_true(req.path.contains("start=2"))
        [
          batch_created_note("CCCC2345", Some("BCDE2345"), note="<p>body</p>"),
          batch_created_note("ABCD6789", Some("ABCD2345"), note="<p>body</p>"),
        ]
      }
      batch_scan_page(conn, "4", entries)
    },
  )
}

///|
async fn batch_scan_page(
  conn : @http.ServerConnection,
  total : String,
  entries : Array[Json],
  id~ : String = "writer",
  version~ : String = "12",
) -> Unit {
  conn.send_response(200, "Page", extra_headers={
    "Zotero-Server-ID": id,
    "Last-Modified-Version": version,
    "Total-Results": total,
  })
  conn.write(@utf8.encode(Json::array(entries).stringify()))
}

///|
async test "create_batch marks a scan incomplete for repeated candidate and non-candidate keys" {
  for matches in [true, false] {
    create_service(
      conn => send_created(conn, {}),
      (client, paths, _, _) => {
        let grant = client.authorize("Fixture")
        paths.clear()
        let draft = @zotctl.NewItem::note(Text("body"))
        let op = client.personal_library().items().create_batch([draft])
        guard op.submit(grant) is [Unknown(u)] else { fail("expected unknown") }
        assert_false(u.checked_complete)
        assert_eq(
          u.candidates.map(k => k.0),
          if matches {
            ["BBBB2345"]
          } else {
            []
          },
        )
        assert_eq(paths.length(), 5)
        assert_true(
          paths[3].contains("start=0") && paths[4].contains("start=1"),
        )
      },
      get=(req, conn) => {
        assert_true(
          req.path.contains("start=0") || req.path.contains("start=1"),
        )
        let note = if matches { "<p>body</p>" } else { "not a candidate" }
        batch_scan_page(conn, "2", [batch_created_note("BBBB2345", None, note~)])
      },
    )
  }
}

///|
async test "create_batch keeps partial page evidence without claiming an interrupted scan is complete" {
  for failure in ["failed-page", "other-instance", "version-drift"] {
    create_service(
      conn => send_created(conn, {}),
      (client, paths, _, _) => {
        let grant = client.authorize("Fixture")
        paths.clear()
        let draft = @zotctl.NewItem::note(Text("body"))
        let op = client.personal_library().items().create_batch([draft])
        guard op.submit(grant) is [Unknown(u)] else { fail("expected unknown") }
        assert_false(u.checked_complete)
        assert_true(
          u.failure.reason is InvalidResponse &&
          u.failure.http_status == Some(200),
        )
        assert_eq(
          u.candidates.map(k => k.0),
          if failure == "version-drift" {
            ["BBBB2345", "CCCC2345"]
          } else {
            ["BBBB2345"]
          },
        )
        assert_eq(paths.length(), 5)
        assert_true(
          paths[3].contains("start=0") && paths[4].contains("start=1"),
        )
      },
      get=(req, conn) => {
        if req.path.contains("start=0") {
          return batch_scan_page(conn, "2", [
            batch_created_note("BBBB2345", None, note="<p>body</p>"),
          ])
        }
        assert_true(req.path.contains("start=1"))
        if failure == "failed-page" {
          return conn.send_response(403, "Blocked")
        }
        batch_scan_page(
          conn,
          "2",
          [batch_created_note("CCCC2345", None, note="<p>body</p>")],
          id=if failure == "other-instance" { "foreign" } else { "writer" },
          version=if failure == "version-drift" { "13" } else { "12" },
        )
      },
    )
  }
}

///|
async test "create_batch excludes a foreign-library note from an otherwise matching recovery page" {
  create_service(
    conn => send_created(conn, {}),
    (client, paths, tokens, payloads) => {
      let grant = client.authorize("Fixture")
      paths.clear()
      let draft = @zotctl.NewItem::note(
        Text("body"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let op = client.personal_library().items().create_batch([draft])
      guard op.submit(grant) is [Unknown(u)] else { fail("expected unknown") }
      assert_true(u.library is Personal && !u.checked_complete)
      assert_true(u.parent is Some(key) && key.0 == "ABCD2345")
      assert_eq(u.candidates.map(k => k.0), ["BBBB2345"])
      assert_true(
        op.outcomes() is Some([Unknown(saved)]) &&
        !saved.checked_complete &&
        saved.candidates.map(k => k.0) == ["BBBB2345"],
      )
      assert_eq(tokens.length(), 1)
      assert_eq(payloads.length(), 1)
      assert_eq(paths, [
        "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items", "/api/", "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc",
        "/api/users/0/items?start=1&limit=100&sort=dateModified&direction=desc",
      ])
    },
    get=(req, conn) => {
      if req.path == "/api/users/0/items/ABCD2345" {
        return batch_parent(conn, "ABCD2345")
      }
      let first = req.path.contains("start=0")
      let key = if first { "BBBB2345" } else { "CCCC2345" }
      let row = batch_created_note(key, Some("ABCD2345"), note="<p>body</p>")
      if !first {
        guard row is Object(fields) else { fail("expected object fixture") }
        fields["library"] = { "type": "group", "id": 7 }
      }
      batch_scan_page(conn, "2", [row])
    },
  )
}
