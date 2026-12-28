///|
async test "independent Native SDK consumer authorizes and submits a new child note in a group" {
  let instance = "group-note-create-example"
  let path = "/api/groups/9007199254740993/items"
  let parent = path + "/ABCD2345"
  with_group_example(
    instance,
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_true(
        req.headers.get("Authorization") is None &&
        req.headers.get("Cookie") is None,
      )
      match req.path {
        "/api/local/authorize" => {
          assert_true(req.meth is Post)
          assert_eq(req.headers.get("Zotero-API-Key"), None)
          assert_eq(
            conn.read_all(),
            b"{\"appName\":\"Synthetic group example\"}",
          )
          conn.send_response(200, "Grant", extra_headers={
            "Zotero-Server-ID": instance,
          })
          conn.text.write("{\"key\":\"ExampleOnly\",\"remember\":false}")
        }
        p if p == parent => {
          assert_true(req.meth is Get)
          assert_eq(conn.read_all(), b"")
          assert_eq(req.headers.get("Zotero-API-Key"), None)
          conn.send_response(200, "Parent", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "9007199254740995",
          })
          let body =
            #|{"key":"ABCD2345","version":9007199254740995,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"book","title":"Group guide"}}
          conn.text.write(body)
        }
        p if p == path => {
          assert_true(req.meth is Post)
          assert_eq(req.headers.get("Zotero-API-Key"), Some("ExampleOnly"))
          assert_true(req.headers.get("Zotero-Write-Token") is Some(_))
          // Check the caller's draft at the wire boundary, not only the receipt.
          assert_eq(@json.parse(@utf8.decode(conn.read_all())), [
            {
              "itemType": "note",
              "parentItem": "ABCD2345",
              "note": "<p>Scope &amp; limits</p>",
            },
          ])
          conn.send_response(200, "Created", extra_headers={
            "Zotero-Server-ID": instance,
            "Last-Modified-Version": "9007199254740997",
          })
          let report =
            #|{"successful":{"0":{"key":"EFGH2345","version":9007199254740997,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","note":"normalized","parentItem":"ABCD2345"}}},"success":{"0":"EFGH2345"},"failed":{},"unchanged":{}}
          conn.text.write(report)
        }
        _ => fail("unexpected example request")
      }
    },
    (client, paths) => {
      let items = client
        .group_library(@sdk.GroupId::parse("9007199254740993"))
        .items()
      let draft = @sdk.NewItem::note(
        Text("Scope & limits"),
        parent=@sdk.ItemKey::parse("ABCD2345"),
      )
      let op = items.create(draft)
      assert_true(op.outcome() is None && paths.is_empty())
      let grant = client.authorize("Synthetic group example")
      assert_false(grant.remember)
      assert_true(
        op.submit(grant) is Created(key, version) &&
        key.0 == "EFGH2345" &&
        version.0 == 9007199254740997L,
      )
      assert_eq(paths, ["/api/", "/api/local/authorize", "/api/", parent, path])
    },
    allow_write=true,
  )
}
