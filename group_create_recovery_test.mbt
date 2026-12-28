///|
fn assert_group_uncertainty(
  u : @zotctl.UnconfirmedCreate,
  status : Int32,
  parent : Bool,
  keys : Array[String],
) -> Unit raise {
  assert_true(u.library is Group(g) && g.0 == 9007199254740993L)
  assert_eq(u.server_id.0, "writer")
  assert_eq(u.index, 0)
  assert_eq(
    u.parent.map(k => k.0),
    if parent {
      Some("ABCD2345")
    } else {
      None
    },
  )
  assert_eq(
    u.parent_version.map(v => v.0),
    if parent {
      Some(9007199254740995L)
    } else {
      None
    },
  )
  assert_eq(u.response_keys.map(k => k.0), keys)
  assert_eq(u.failure.operation, "items.create")
  assert_eq(u.failure.http_status, Some(status))
  assert_true(
    u.failure.item_key is None && u.failure.retry_after_seconds is None,
  )
  let diagnostic = @debug.to_string(u.failure)
  for secret in ["ABCD6789", "DraftBodySentinel", "ReplyBodySentinel"] {
    assert_false(diagnostic.contains(secret))
  }
}

///|
async test "group CreateOperation never confirms a foreign report or replays an uncertain POST" {
  let path = "/api/groups/9007199254740993/items"
  let invalid = (reason : @zotctl.Reason) => reason is InvalidResponse
  let cases : Array[
    (String, Bool, Int32, (@zotctl.Reason) -> Bool, Array[String], Bool),
  ] = [
    ("group", true, 200, invalid, ["EFGH2345"], true),
    ("user", true, 200, invalid, ["EFGH2345"], true),
    ("parent", true, 200, invalid, ["EFGH2345"], true),
    ("412", false, 412, reason => reason is HttpError, [], true),
    ("instance", false, 200, reason => reason is InstanceChanged, [], false),
  ]
  for (mode, parent, status, reason, keys, rediscover) in cases {
    let mut replied = false
    create_service(
      conn => {
        replied = true
        match mode {
          "412" => {
            conn.send_response(412, "Uncertain", extra_headers={
              "Zotero-Server-ID": "writer",
            })
            conn.text.write("ReplyBodySentinel")
          }
          "instance" => {
            conn.send_response(200, "Foreign", extra_headers={
              "Zotero-Server-ID": "other",
              "Last-Modified-Version": "12",
            })
            conn.text.write(
              group_write_report("9007199254740993", None).stringify(),
            )
          }
          _ => {
            let report = group_write_report(
              match mode {
                "group" => "9007199254740992"
                "user" => "personal"
                _ => "9007199254740993"
              },
              Some(if mode == "parent" { "ZZZZ2345" } else { "ABCD2345" }),
            )
            send_created(conn, report)
          }
        }
      },
      (client, paths, tokens, _) => {
        let grant = client.authorize("Synthetic group writer")
        let items = client
          .group_library(@zotctl.GroupId::parse("9007199254740993"))
          .items()
        let body = @zotctl.Text("DraftBodySentinel")
        let draft = if parent {
          @zotctl.NewItem::note(body, parent=@zotctl.ItemKey::parse("ABCD2345"))
        } else {
          @zotctl.NewItem::note(body)
        }
        let op = items.create(draft)
        paths.clear()
        guard op.submit(grant) is Unknown(u) else {
          fail("unsafe confirmation")
        }
        assert_group_uncertainty(u, status, parent, keys)
        assert_true(reason(u.failure.reason))
        assert_true(u.candidates.is_empty() && !u.checked_complete)
        u.response_keys.clear()
        guard op.outcome() is Some(Unknown(saved)) else {
          fail("lost unknown outcome")
        }
        assert_group_uncertainty(saved, status, parent, keys)
        assert_true(reason(saved.failure.reason))
        assert_true(saved.candidates.is_empty() && !saved.checked_complete)
        assert_true(refused(op, grant).reason is InputError)
        assert_eq(tokens.length(), 1)
        let expected = ["/api/"]
        if parent {
          expected.push(path + "/ABCD2345")
        }
        expected.push(path)
        if rediscover {
          expected.push("/api/")
        }
        assert_eq(paths, expected)
      },
      remember=false,
      discovered_id=() => if replied { "switched" } else { "writer" },
      write_paths=[path],
      get=(req, conn) => {
        assert_eq(req.path, path + "/ABCD2345")
        group_write_parent(conn, "9007199254740993", "9007199254740995")
      },
    )
  }
}

///|
async test "personal CreateOperation rejects a group success document" {
  create_service(
    conn => send_created(conn, group_write_report("7", None)),
    (client, paths, tokens, _) => {
      let grant = client.authorize("Synthetic personal writer")
      paths.clear()
      let op = client
        .personal_library()
        .items()
        .create(@zotctl.NewItem::note(Text("DraftBodySentinel")))
      guard op.submit(grant) is Unknown(u) else { fail("unsafe confirmation") }
      assert_true(
        u.library is Personal &&
        u.failure.reason is InvalidResponse &&
        u.checked_complete,
      )
      assert_eq(u.response_keys.map(k => k.0), ["EFGH2345"])
      assert_true(u.candidates.is_empty())
      assert_eq(tokens.length(), 1)
      assert_eq(paths, [
        "/api/", "/api/users/0/items", "/api/", "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc",
      ])
    },
    get=(req, conn) => {
      assert_eq(
        req.path,
        "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc",
      )
      conn.send_response(200, "Empty", extra_headers={
        "Zotero-Server-ID": "writer",
        "Total-Results": "0",
        "Last-Modified-Version": "12",
      })
      conn.text.write("[]")
    },
  )
}

///|
fn group_check_note(
  key : String,
  id~ : String = "9007199254740993",
  parent~ : String = "ABCD2345",
  html~ : String = "<p>DraftBodySentinel</p>",
  deleted~ : Bool = false,
) -> Json {
  {
    "key": key,
    "version": 3,
    "library": write_library(id),
    "data": {
      "itemType": "note",
      "parentItem": parent,
      "note": html,
      "deleted": deleted,
    },
  }
}

///|
async test "group CreateOperation scans only matching notes on selected group pages" {
  let path = "/api/groups/9007199254740993/items"
  let parent = path + "/ABCD2345"
  let first = path + "?start=0&limit=100&sort=dateModified&direction=desc"
  let second = path + "?start=2&limit=100&sort=dateModified&direction=desc"
  for
    (mode, candidates, complete) in [
      ("stable", ["AAAA2345"], true),
      ("repeat", ["AAAA2345"], true),
      ("two matches", ["AAAA2345", "CCCC2345"], true),
      ("wrong group", ["AAAA2345"], false),
      ("missing instance", ["AAAA2345"], false),
    ] {
    create_service(
      conn => {
        let report = group_write_report("9007199254740993", Some("ABCD2345"))
        guard report is Object(fields) else { fail("report fixture") }
        fields.remove("success")
        send_created(conn, report)
      },
      (client, paths, tokens, _) => {
        let grant = client.authorize("Synthetic group writer")
        let draft = @zotctl.NewItem::note(
          Text("DraftBodySentinel"),
          parent=@zotctl.ItemKey::parse("ABCD2345"),
        )
        let op = client
          .group_library(@zotctl.GroupId::parse("9007199254740993"))
          .items()
          .create(draft)
        paths.clear()
        guard op.submit(grant) is Unknown(u) else {
          fail("candidate cannot prove creation")
        }
        assert_group_uncertainty(u, 200, true, ["EFGH2345"])
        assert_true(u.failure.reason is InvalidResponse)
        assert_eq(u.candidates.map(k => k.0), candidates)
        assert_eq(u.checked_complete, complete)
        u.candidates.clear()
        guard op.outcome() is Some(Unknown(saved)) else {
          fail("lost unknown outcome")
        }
        assert_group_uncertainty(saved, 200, true, ["EFGH2345"])
        assert_true(saved.failure.reason is InvalidResponse)
        assert_eq(saved.candidates.map(k => k.0), candidates)
        assert_eq(saved.checked_complete, complete)
        assert_true(refused(op, grant).reason is InputError)
        assert_eq(paths, ["/api/", parent, path, "/api/", first, second])
        assert_eq(tokens.length(), 1)
      },
      remember=false,
      write_paths=[path],
      get=(req, conn) => {
        if req.path == parent {
          return group_write_parent(
            conn, "9007199254740993", "9007199254740995",
          )
        }
        assert_true(req.path == first || req.path == second)
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "writer",
          "Total-Results": "6",
          "Last-Modified-Version": "12",
        }
        if req.path == second && mode == "missing instance" {
          headers.remove("Zotero-Server-ID")
        }
        conn.send_response(200, "Page", extra_headers=headers)
        let page : Json = if req.path == first {
          [
            group_check_note("AAAA2345"),
            group_check_note("BBBB2345", parent="ZZZZ2345"),
          ]
        } else {
          let last = match mode {
            "stable" => group_check_note("CCCC2345", parent="ZZZZ2345")
            "repeat" => group_check_note("AAAA2345")
            // The two-match control and wrong-group case differ only in the ID.
            _ =>
              group_check_note(
                "CCCC2345",
                id=if mode == "wrong group" {
                  "9007199254740992"
                } else {
                  "9007199254740993"
                },
              )
          }
          [
            group_check_note("DDDD2345", deleted=true),
            group_check_note("EEEE2345", html="Different HTML"),
            group_check_note("ABCD6789"),
            last,
          ]
        }
        conn.text.write(page.stringify())
      },
    )
  }
}
