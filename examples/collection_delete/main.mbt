///|
async fn serve_delete_example(
  erased : Ref[Bool],
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let headers : @http.Headers = {
    "Zotero-Server-ID": "collection-delete-example",
  }
  let root : Json = {
    "key": "AAAA2345",
    "version": 8,
    "library": { "type": "group", "id": 7 },
    "data": { "name": "Synthetic papers", "parentCollection": false },
  }
  let item : Json = {
    "key": "ITEM2345",
    "version": 9,
    "library": { "type": "group", "id": 7 },
    "data": {
      "itemType": "book",
      "title": "Synthetic book",
      "collections": if erased.val {
        []
      } else {
        ["AAAA2345"]
      },
    },
  }
  let (status, body) = match (req.meth, req.path) {
    (Get, "/api/") => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      (200, "")
    }
    (Get, "/api/groups/7/collections?start=0&limit=100") => {
      assert_false(erased.val)
      headers["Total-Results"] = "1"
      headers["Last-Modified-Version"] = "10"
      (200, Json::array([root]).stringify())
    }
    (Get, "/api/groups/7/collections/AAAA2345") =>
      if erased.val {
        (404, "")
      } else {
        headers["Last-Modified-Version"] = "8"
        (200, root.stringify())
      }
    (
      Get,
      "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
    ) => {
      assert_false(erased.val)
      headers["Total-Results"] = "1"
      headers["Last-Modified-Version"] = "10"
      (200, Json::array([item]).stringify())
    }
    (Get, "/api/groups/7/items/ITEM2345") if erased.val => {
      headers["Last-Modified-Version"] = "9"
      (200, item.stringify())
    }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      (200, "{\"key\":\"ExampleDeleteGrant123\",\"remember\":false}")
    }
    (Delete, "/api/groups/7/collections/AAAA2345") => {
      assert_false(erased.val)
      assert_eq(
        req.headers.get("Zotero-API-Key"),
        Some("ExampleDeleteGrant123"),
      )
      assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("8"))
      assert_eq(conn.read_all(), b"")
      erased.val = true
      headers["Last-Modified-Version"] = "11"
      (204, "")
    }
    _ => fail("unexpected synthetic fixture request")
  }
  conn.send_response(status, "Fixture", extra_headers=headers)
  if !body.is_empty() {
    conn.text.write(body)
  }
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let erased = Ref(false)
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          serve_delete_example(erased, req, conn)
        })
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let collections = library.collections()
      let preview = collections.delete(Name("Synthetic papers"))
      let target = preview.entries[0].key
      assert_true(preview.incomplete)
      assert_eq(preview.impact[0].member_keys[0].0, "ITEM2345")
      let op = preview.operation()
      let result = op.submit(accept=AcceptPermanentCascade, authorize=() => {
        client.authorize("Synthetic deletion example")
      })
      assert_true(result.outcome is CollectionDeleted)
      try collections.get(target) catch {
        @sdk.ClientError(f) => assert_true(f.reason is NotFound)
        e => raise e
      } noraise {
        _ => fail("expected collection to be gone")
      }
      let item = library.items().get(@sdk.ItemKey::parse("ITEM2345"))
      assert_true(item.raw is { "data": { "collections": [], .. }, .. })
      println(
        "Synthetic collection \{target.0} deleted; item \{item.key.0} preserved. Visible impact was incomplete.",
      )
    })
  })
}
