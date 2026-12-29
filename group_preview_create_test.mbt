///|
async fn with_group_create_preview(
  respond : async (Int32, @http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[String]) -> Unit,
  root_instance~ : (Int32) -> String = _ => "preview-fixture",
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let paths = []
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true) <| () => {
        server.run_forever() <| ((req, conn) => {
          let index = paths.length()
          paths.push(req.path)
          assert_true(req.meth is Get)
          assert_false(req.path.contains("?"))
          for
            name in [
              "Authorization", "Proxy-Authorization", "Cookie", "Zotero-API-Key",
              "Zotero-Write-Token", "If-Match", "If-None-Match", "If-Modified-Since",
              "If-Unmodified-Since", "If-Range", "If-Modified-Since-Version", "If-Unmodified-Since-Version",
              "Transfer-Encoding",
            ] {
            assert_eq(req.headers.get(name), None)
          }
          assert_eq(req.headers.get("Content-Length").unwrap_or("0"), "0")
          for name, value in req.headers {
            assert_false(name.to_string().contains("PreviewDraftSentinel"))
            assert_false(value.contains("PreviewDraftSentinel"))
          }
          assert_eq(conn.read_all(), b"")
          if req.path == "/api/" {
            assert_eq(req.headers.get("Zotero-Server-ID"), None)
            conn.send_response(200, "OK", extra_headers={
              "Zotero-Server-ID": root_instance(index),
              "Zotero-API-Version": "3",
              "X-Zotero-Version": "10.0.11",
              "Zotero-Schema-Version": "44",
            })
            conn.text.write("PreviewResponseSentinel")
          } else {
            assert_eq(
              req.headers.get("Zotero-Server-ID"),
              Some("preview-fixture"),
            )
            assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
            respond(index, req, conn)
          }
          conn.end_response()
        })
      }
      run(
        @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
        paths,
      )
    }
  })
}

///|
async test "group Items::preview_create rediscovers a standalone target without sending its draft" {
  with_group_create_preview(
    (_, _, _) => fail("standalone preview may only discover the service"),
    (client, paths) => {
      let items = client
        .group_library(@zotctl.GroupId::parse("9007199254740993"))
        .items()
      let draft = @zotctl.NewItem::note(Text("PreviewDraftSentinel &"))
      let expected : Json = {
        "itemType": "note",
        "note": "<p>PreviewDraftSentinel &amp;</p>",
      }
      let first = items.preview_create(draft)
      assert_eq(paths, ["/api/"])
      assert_eq(first.server_id.0, "preview-fixture")
      assert_true(first.library is Group(id) && id.0 == 9007199254740993L)
      assert_true(first.parent is None && first.parent_version is None)
      assert_eq(first.after, expected)
      guard first.after is Object(fields) else {
        fail("expected proposed note fields")
      }
      fields["note"] = "local edit"
      let second = items.preview_create(draft)
      assert_eq(paths, ["/api/", "/api/"])
      assert_eq(second.server_id.0, "preview-fixture")
      assert_true(second.library is Group(id) && id.0 == 9007199254740993L)
      assert_true(second.parent is None && second.parent_version is None)
      assert_eq(second.after, expected)
      assert_eq(first.after, { "itemType": "note", "note": "local edit" })
    },
  )
}

///|
async test "group Items::preview_create rereads a same-key parent in the selected library" {
  let samples : Array[(String, String, Int64, Int64, Map[String, Json])] = [
    ("/api/users/0/items/ABCD2345", "user", 0L, 0L, {}),
    (
      "/api/groups/7/items/ABCD2345",
      "group",
      7L,
      9007199254740993L,
      { "deleted": false },
    ),
    ("/api/groups/8/items/ABCD2345", "group", 8L, 8L, {}),
    ("/api/groups/7/items/ABCD2345", "group", 7L, 9007199254740995L, {}),
  ]
  with_group_create_preview(
    (index, req, conn) => {
      guard samples.get(index / 2) is Some((path, kind, id, version, extras)) else {
        fail("unexpected preview parent request at index \{index}: \{req.path}")
      }
      assert_eq(req.path, path)
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Last-Modified-Version": version.to_string(),
      }
      if id != 8L {
        headers["Zotero-Server-ID"] = "preview-fixture"
      }
      conn.send_response(200, "OK", extra_headers=headers)
      let data : Map[String, Json] = {
        "itemType": "book",
        "title": "Parent title from \{kind} \{id}",
        "abstractNote": "PreviewParentSentinel",
      }
      for name, value in extras {
        data[name] = value
      }
      let fields = Json::object(data).stringify()
      conn.text.write(
        "{\"key\":\"ABCD2345\",\"version\":\{version},\"library\":{\"type\":\"\{kind}\",\"id\":\{id}},\"data\":\{fields}}",
      )
    },
    (client, paths) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let draft = @zotctl.NewItem::note(
        Text("PreviewDraftSentinel & <B>\r\n第二行"),
        parent=key,
      )
      let personal = client.personal_library().items()
      let group7 = client.group_library(@zotctl.GroupId::parse("7")).items()
      let group8 = client.group_library(@zotctl.GroupId::parse("8")).items()
      let expected_paths = []
      for i, items in [personal, group7, group8, group7] {
        let (path, kind, id, version, _) = samples[i]
        let plan = items.preview_create(draft)
        assert_eq(plan.server_id.0, "preview-fixture")
        if kind == "user" {
          assert_true(plan.library is Personal)
        } else {
          assert_true(plan.library is Group(group) && group.0 == id)
        }
        assert_true(plan.parent is Some(parent) && parent.0 == "ABCD2345")
        assert_true(plan.parent_version is Some(v) && v.0 == version)
        assert_eq(plan.after, {
          "itemType": "note",
          "parentItem": "ABCD2345",
          "note": "<p>PreviewDraftSentinel &amp; &lt;B&gt;<br>第二行</p>",
        })
        expected_paths.push("/api/")
        expected_paths.push(path)
        assert_eq(paths, expected_paths)
      }
    },
  )
}

///|
fn check_group_create_preview_failure(
  failure : @zotctl.Failure,
  is_reason : (@zotctl.Reason) -> Bool,
  operation : String,
  status : Int32,
  key : String?,
) -> Unit raise {
  assert_true(is_reason(failure.reason))
  assert_eq(failure.operation, operation)
  assert_eq(failure.http_status, Some(status))
  assert_eq(failure.item_key.map(key => key.0), key)
  assert_eq(failure.retry_after_seconds, None)
  let rendered = @debug.to_string(failure)
  assert_false(rendered.contains("PreviewResponseSentinel"))
  assert_false(rendered.contains("PreviewDraftSentinel"))
}

///|
async test "group Items::preview_create rejects a foreign parent and rereads a vanished parent" {
  let path = "/api/groups/7/items/ABCD2345"
  let mut kind = "group"
  let mut id = 7
  let mut status = 200
  with_group_create_preview(
    (_, req, conn) => {
      assert_eq(req.path, path)
      conn.send_response(status, "OK", extra_headers={
        "Last-Modified-Version": "9",
        "Zotero-Server-ID": "preview-fixture",
      })
      conn.text.write(
        "{\"key\":\"ABCD2345\",\"version\":9,\"library\":{\"type\":\"\{kind}\",\"id\":\{id}},\"data\":{\"itemType\":\"book\",\"title\":\"PreviewResponseSentinel\"}}",
      )
    },
    (client, paths) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let draft = @zotctl.NewItem::note(
        Text("PreviewDraftSentinel"),
        parent=key,
      )
      let plan = items.preview_create(draft)
      assert_true(plan.parent_version is Some(version) && version.0 == 9L)
      assert_eq(paths, ["/api/", path])
      for (library_type, library_id) in [("group", 8), ("user", 7)] {
        kind = library_type
        id = library_id
        paths.clear()
        let failure = expect_failure(() => ignore(items.preview_create(draft)))
        check_group_create_preview_failure(
          failure,
          reason => reason is InvalidResponse,
          "items.get",
          200,
          None,
        )
        assert_eq(paths, ["/api/", path])
      }
      kind = "group"
      id = 7
      // Reestablish a successful observation immediately before the item disappears.
      paths.clear()
      ignore(items.preview_create(draft))
      assert_eq(paths, ["/api/", path])
      status = 404
      paths.clear()
      let failure = expect_failure(() => ignore(items.preview_create(draft)))
      check_group_create_preview_failure(
        failure,
        reason => reason is NotFound,
        "items.get",
        404,
        Some(key.0),
      )
      assert_eq(paths, ["/api/", path])
    },
  )
}

///|
const GROUP_PREVIEW_PARENT_V9 =
  #|{"key":"ABCD2345","version":9,"library":{"type":"group","id":7},"data":{"itemType":"book","title":"PreviewResponseSentinel"}}

///|
async test "group Items::preview_create propagates parent authorization and instance failures" {
  let path = "/api/groups/7/items/ABCD2345"
  let mut status = 401
  with_group_create_preview(
    (_, req, conn) => {
      assert_eq(req.path, path)
      conn.send_response(status, "OK", extra_headers={
        "Last-Modified-Version": "9",
        "Zotero-Server-ID": if status == 401 {
          "preview-fixture"
        } else {
          "other-instance"
        },
      })
      conn.text.write(GROUP_PREVIEW_PARENT_V9)
    },
    (client, paths) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let draft = @zotctl.NewItem::note(
        Text("PreviewDraftSentinel"),
        parent=key,
      )
      let denied = expect_failure(() => ignore(items.preview_create(draft)))
      check_group_create_preview_failure(
        denied,
        reason => reason is AuthRequired,
        "items.get",
        401,
        Some(key.0),
      )
      assert_eq(paths, ["/api/", path])
      status = 200
      paths.clear()
      let changed = expect_failure(() => ignore(items.preview_create(draft)))
      check_group_create_preview_failure(
        changed,
        reason => reason is InstanceChanged,
        "items.get",
        200,
        None,
      )
      assert_eq(paths, ["/api/", path])
    },
  )
}

///|
async test "group Items::preview_create stops after discovery changes a bound instance" {
  let path = "/api/groups/7/items/ABCD2345"
  with_group_create_preview(
    (_, req, conn) => {
      assert_eq(req.path, path)
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": "9",
      })
      conn.text.write(GROUP_PREVIEW_PARENT_V9)
    },
    (client, paths) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let draft = @zotctl.NewItem::note(
        Text("PreviewDraftSentinel"),
        parent=key,
      )
      let plan = items.preview_create(draft)
      assert_eq(plan.server_id.0, "preview-fixture")
      assert_eq(paths, ["/api/", path])
      let changed = expect_failure(() => ignore(items.preview_create(draft)))
      check_group_create_preview_failure(
        changed,
        reason => reason is InstanceChanged,
        "server_info",
        200,
        None,
      )
      assert_eq(paths, ["/api/", path, "/api/"])
    },
    root_instance=index => {
      if index == 0 {
        "preview-fixture"
      } else {
        "other-instance"
      }
    },
  )
}

///|
async test "group Items::preview_create rejects non-live or malformed parents without following links" {
  let path = "/api/groups/7/items/ABCD2345"
  let cases : Array[(Json, Bool)] = [
    (
      {
        "itemType": "note",
        "note": "PreviewResponseSentinel",
        "parentItem": "EFGH2345",
      },
      false,
    ),
    (
      {
        "itemType": "book",
        "title": "PreviewResponseSentinel",
        "deleted": true,
      },
      false,
    ),
    (
      {
        "itemType": "book",
        "title": "PreviewResponseSentinel",
        "parentItem": null,
      },
      true,
    ),
    (
      { "itemType": "book", "title": "PreviewResponseSentinel", "deleted": 1 },
      true,
    ),
  ]
  for (data, malformed) in cases {
    with_group_create_preview(
      (_, req, conn) => {
        assert_eq(req.path, path)
        conn.send_response(200, "OK", extra_headers={
          "Last-Modified-Version": "9",
          "Zotero-Server-ID": "preview-fixture",
        })
        let raw : Json = {
          "key": "ABCD2345",
          "version": 9,
          "library": { "type": "group", "id": 7 },
          "data": data,
        }
        conn.text.write(raw.stringify())
      },
      (client, paths) => {
        let items = client.group_library(@zotctl.GroupId::parse("7")).items()
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let draft = @zotctl.NewItem::note(
          Text("PreviewDraftSentinel"),
          parent=key,
        )
        let failure = expect_failure(() => ignore(items.preview_create(draft)))
        check_group_create_preview_failure(
          failure,
          reason => {
            if malformed {
              reason is InvalidResponse
            } else {
              reason is InputError
            }
          },
          "items.preview_create",
          200,
          Some(key.0),
        )
        assert_eq(paths, ["/api/", path])
      },
    )
  }
}
