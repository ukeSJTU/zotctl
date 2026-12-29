///|
async fn serve_collection_example(
  saved : Ref[Bool],
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let headers : @http.Headers = {
    "Zotero-Server-ID": "collection-write-example",
  }
  let row : Json = {
    "key": "AAAA2345",
    "version": 11,
    "library": { "type": "group", "id": 7 },
    "data": { "name": "Synthetic papers", "parentCollection": false },
  }
  let body = match (req.meth, req.path) {
    (Get, "/api/") => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      ""
    }
    (Get, "/api/groups/7/collections?start=0&limit=100") => {
      assert_false(saved.val)
      assert_true(req.headers.get("Zotero-API-Key") is None)
      headers["Total-Results"] = "0"
      headers["Last-Modified-Version"] = "10"
      "[]"
    }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      (
        #|{"key":"ExampleGrant123","remember":false}
      )
    }
    (Post, "/api/groups/7/collections") => {
      assert_false(saved.val)
      assert_eq(req.headers.get("Zotero-API-Key"), Some("ExampleGrant123"))
      assert_true(req.headers.get("Zotero-Write-Token") is Some(_))
      assert_eq(
        conn.read_all(),
        b"[{\"name\":\"Synthetic papers\",\"parentCollection\":false}]",
      )
      saved.val = true
      headers["Last-Modified-Version"] = "11"
      let response : Json = {
        "successful": { "0": row },
        "success": { "0": "AAAA2345" },
        "unchanged": {},
        "failed": {},
      }
      response.stringify()
    }
    (Get, "/api/groups/7/collections/AAAA2345") => {
      assert_true(saved.val)
      assert_true(req.headers.get("Zotero-API-Key") is None)
      headers["Last-Modified-Version"] = "11"
      row.stringify()
    }
    _ => fail("unexpected example request")
  }
  conn.send_response(200, "Fixture", extra_headers=headers)
  conn.text.write(body)
  conn.end_response()
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let saved = Ref(false)
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          serve_collection_example(saved, req, conn)
        })
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let collections = client
        .group_library(@sdk.GroupId::parse("7"))
        .collections()
      let preview = collections.preview_create("Synthetic papers")
      assert_true(preview.entries[0].before is None)
      let operation = preview.operation()
      let result = operation.submit(
        grant=client.authorize("Collection example"),
      )
      guard result.entries[0].outcome is CollectionSaved(key, Some(version)) else {
        fail("fixture write unconfirmed")
      }
      let readback = collections.get(key)
      assert_eq(readback.version.0, version.0)
      assert_eq(readback.name, "Synthetic papers")
      println("\{readback.name} (\{key.0}), object version \{version.0}")
    }
  })
}
