///|
async test "independent Native SDK consumer previews changed and unchanged group note replacements" {
  let path = "/api/groups/9007199254740993/items/ABCD2345"
  with_group_example(
    "group-replacement-example",
    (req, conn) => {
      assert_eq(req.path, path)
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(req.headers.get("Zotero-API-Key") is None)
      assert_true(req.headers.get("If-Modified-Since-Version") is None)
      assert_eq(conn.read_all(), b"")
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": "group-replacement-example",
        "Last-Modified-Version": "9007199254740995",
      })
      let body =
        #|{"key":"ABCD2345","version":9007199254740995,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"<p>Scope &amp; limits</p>","parentItem":"EFGH2345"}}
      conn.text.write(body)
    },
    (client, paths) => {
      let group = @sdk.GroupId::parse("9007199254740993")
      let key = @sdk.ItemKey::parse("ABCD2345")
      let notes = client.group_library(group).notes()
      let unchanged : @sdk.NoteUpdatePreview = notes.preview_update(
        key,
        Text("Scope & limits"),
      )
      let replacement : @sdk.NoteUpdatePreview = notes.preview_update(
        key,
        Html("<p><strong>New scope</strong></p>"),
      )
      for preview in [unchanged, replacement] {
        assert_eq(preview.server_id.0, "group-replacement-example")
        assert_true(preview.library is Group(id) && id.0 == group.0)
        assert_eq(preview.key.0, "ABCD2345")
        assert_eq(preview.parent.map(parent => parent.0), Some("EFGH2345"))
        assert_eq(preview.version.0, 9007199254740995L)
        assert_eq(preview.before, "<p>Scope &amp; limits</p>")
      }
      assert_false(unchanged.changed)
      assert_eq(unchanged.after, "<p>Scope &amp; limits</p>")
      assert_true(replacement.changed)
      assert_eq(replacement.after, "<p><strong>New scope</strong></p>")
      assert_eq(paths, ["/api/", path, "/api/", path])
    },
  )
}

///|
async test "independent Native SDK consumer authorizes and submits a previewed group note replacement" {
  let instance = "group-replacement-submit-example"
  let items = "/api/groups/9007199254740993/items"
  let detail = items + "/ABCD2345"
  with_group_example(
    instance,
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(req.headers.get("Zotero-Write-Token") is None)
      match req.path {
        p if p == detail => {
          assert_true(
            req.meth is Get && req.headers.get("Zotero-API-Key") is None,
          )
          assert_eq(conn.read_all(), b"")
          conn.send_response(200, "OK", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "9007199254740993",
          })
          let reply =
            #|{"key":"ABCD2345","version":9007199254740993,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"<p>Old scope</p>","parentItem":"EFGH2345"}}
          conn.text.write(reply)
        }
        "/api/local/authorize" => {
          assert_true(
            req.meth is Post && req.headers.get("Zotero-API-Key") is None,
          )
          assert_eq(
            conn.read_all(),
            b"{\"appName\":\"Synthetic group replacement\"}",
          )
          conn.send_response(200, "Grant", extra_headers={
            "Zotero-Server-ID": instance,
          })
          conn.text.write("{\"key\":\"ExampleOnly\",\"remember\":false}")
        }
        p if p == items => {
          assert_true(req.meth is Post)
          assert_eq(req.headers.get("Zotero-API-Key"), Some("ExampleOnly"))
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          let body = conn.read_all()
          assert_eq(
            req.headers.get("Content-Length"),
            Some(body.length().to_string()),
          )
          let patch = @json.parse(@utf8.decode(body), preserve_number_repr=true)
          guard patch is Array([Object(fields)]) && fields.length() == 3 else {
            fail("expected only the original key, version and replacement note")
          }
          assert_eq(fields["key"], Json::string("ABCD2345"))
          assert_eq(fields["version"].stringify(), "9007199254740993")
          assert_eq(
            fields["note"],
            Json::string("<p>New scope &amp; limits</p>"),
          )
          conn.send_response(200, "Report", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "9007199254740995",
          })
          let reply =
            #|{"successful":{"0":{"key":"ABCD2345","version":9007199254740994,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"normalized","parentItem":"EFGH2345"}}},"success":{"0":"ABCD2345"},"failed":{},"unchanged":{}}
          conn.text.write(reply)
        }
        _ => fail("unexpected group replacement request")
      }
    },
    (client, paths) => {
      let notes = client
        .group_library(@sdk.GroupId::parse("9007199254740993"))
        .notes()
      let preview = notes.preview_update(
        @sdk.ItemKey::parse("ABCD2345"),
        Text("New scope & limits"),
      )
      assert_true(preview.changed)
      let op = notes.update(preview)
      assert_true(op.outcome() is None)
      assert_eq(paths, ["/api/", detail])
      let grant = client.authorize("Synthetic group replacement")
      assert_true(op.submit(grant) is Updated(v) && v.0 == 9007199254740994L)
      assert_true(op.outcome() is Some(Updated(v)) && v.0 == 9007199254740994L)
      assert_eq(paths, [
        "/api/", detail, "/api/local/authorize", "/api/", detail, items,
      ])
    },
    allow_write=true,
  )
}
