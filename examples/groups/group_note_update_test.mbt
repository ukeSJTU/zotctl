///|
async test "independent Native SDK consumer previews changed and unchanged group note replacements" {
  let path = "/api/groups/9007199254740993/items/ABCD2345"
  with_group_example(
    "group-replacement-example",
    (req, conn) => {
      assert_eq(req.path, path)
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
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
