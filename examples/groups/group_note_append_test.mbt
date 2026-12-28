///|
async test "independent Native SDK consumer explicitly authorizes and submits a previewed group append" {
  let instance = "group-append-example"
  let items = "/api/groups/7/items"
  let detail = items + "/ABCD2345"
  let before = "<div data-schema-version=\"9\" data-citation-items=\"%5B%5D\"><p>Old scope</p></div>"
  let after = "<div data-schema-version=\"9\" data-citation-items=\"%5B%5D\"><p>Old scope</p><p>New &amp; next steps</p></div>"
  with_group_example(
    instance,
    (req, conn) => {
      match req.path {
        p if p == detail => {
          assert_true(req.meth is Get)
          assert_true(req.headers.get("Zotero-API-Key") is None)
          assert_eq(conn.read_all(), b"")
          conn.send_response(200, "Note", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "9",
          })
          let reply : Json = {
            "key": "ABCD2345",
            "version": 9,
            "library": { "type": "group", "id": 7 },
            "data": { "itemType": "note", "note": Json::string(before) },
          }
          conn.text.write(reply.stringify())
        }
        "/api/local/authorize" => {
          assert_true(req.meth is Post)
          assert_eq(
            conn.read_all(),
            b"{\"appName\":\"Synthetic group append\"}",
          )
          conn.send_response(200, "Grant", extra_headers={
            "Zotero-Server-ID": instance,
          })
          conn.text.write("{\"key\":\"ExampleOnly\",\"remember\":false}")
        }
        p if p == items => {
          assert_true(req.meth is Post)
          assert_eq(req.headers.get("Zotero-API-Key"), Some("ExampleOnly"))
          assert_eq(@json.parse(@utf8.decode(conn.read_all())), [
            { "key": "ABCD2345", "version": 9, "note": Json::string(after) },
          ])
          conn.send_response(200, "Report", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "10",
          })
          let reply =
            #|{"successful":{"0":{"key":"ABCD2345","version":10,"library":{"type":"group","id":7},"data":{"itemType":"note","note":"saved"}}},"success":{"0":"ABCD2345"},"failed":{},"unchanged":{}}
          conn.text.write(reply)
        }
        _ => fail("unexpected group append request")
      }
    },
    (client, paths) => {
      let notes = client.group_library(@sdk.GroupId::parse("7")).notes()
      let key = @sdk.ItemKey::parse("ABCD2345")
      let preview : @sdk.NoteUpdatePreview = notes.preview_append(
        key,
        Text("New & next steps"),
      )
      assert_eq(preview.before, before)
      assert_eq(preview.after, after)
      let operation = notes.update(preview)
      assert_true(operation.outcome() is None)
      assert_eq(paths, ["/api/", detail])
      let grant = client.authorize("Synthetic group append")
      assert_true(operation.submit(grant) is Updated(v) && v.0 == 10L)
      assert_eq(paths, [
        "/api/", detail, "/api/local/authorize", "/api/", detail, items,
      ])
    },
    allow_write=true,
  )
}
