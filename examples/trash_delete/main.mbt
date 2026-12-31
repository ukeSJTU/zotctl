///|
async fn serve_fixture(
  erased : Ref[Bool],
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let headers : @http.Headers = {
    "Zotero-Server-ID": "trash-delete-example",
    "Zotero-Schema-Version": "44",
    "Zotero-API-Version": "3",
    "X-Zotero-Version": "10.0.11",
  }
  let book : Json = {
    "key": "BAAK2345",
    "version": 7,
    "library": { "type": "group", "id": 7 },
    "data": { "itemType": "book", "deleted": true },
  }
  let note : Json = {
    "key": "NATE2345",
    "version": 6,
    "library": { "type": "group", "id": 7 },
    "data": { "itemType": "note", "parentItem": "BAAK2345" },
  }
  let (status, body) = match (req.meth, req.path) {
    (Get, "/api/") => (200, "")
    (Get, "/api/groups/7/items?includeTrashed=1&format=versions") if !erased.val => {
      headers["Last-Modified-Version"] = "9"
      headers["Total-Results"] = "2"
      (200, "{\"BAAK2345\":7,\"NATE2345\":6}")
    }
    (
      Get,
      "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&includeTrashed=1",
    ) if !erased.val => {
      headers["Last-Modified-Version"] = "9"
      headers["Total-Results"] = "2"
      (200, Json::array([book, note]).stringify())
    }
    (Get, "/api/groups/7/items/BAAK2345") if !erased.val => {
      headers["Last-Modified-Version"] = "7"
      (200, book.stringify())
    }
    (Get, "/api/groups/7/items/BAAK2345" | "/api/groups/7/items/NATE2345") if erased.val =>
      (404, "")
    (Post, "/api/local/authorize") if !erased.val => {
      ignore(conn.read_all())
      (200, "{\"key\":\"SyntheticExampleGrant\",\"remember\":false}")
    }
    (Delete, "/api/groups/7/items/BAAK2345") if !erased.val => {
      assert_eq(
        req.headers.get("Zotero-API-Key"),
        Some("SyntheticExampleGrant"),
      )
      assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("7"))
      assert_eq(conn.read_all(), b"")
      erased.val = true
      headers["Last-Modified-Version"] = "9"
      (204, "")
    }
    _ => fail("unexpected synthetic request")
  }
  conn.send_response(status, "Synthetic", extra_headers=headers)
  if !body.is_empty() {
    conn.text.write(body)
  }
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let erased = Ref(false)
  @async.with_timeout(5000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => serve_fixture(erased, req, conn))
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let items = client.group_library(@sdk.GroupId::parse("7")).items()
      let key = @sdk.ItemKey::parse("BAAK2345")
      let plan = items.delete(key)
      assert_eq(plan.impact.length(), 2)
      assert_true(
        plan.impact
        .iter()
        .any(row => {
          row.key.0 == "NATE2345" &&
          !row.directly_deleted &&
          row.root.0 == key.0
        }),
      )
      let report = plan
        .operation()
        .submit(accept=AcceptPermanentCascade, authorize=() => {
          client.authorize("Synthetic trash deletion example")
        })
      assert_true(report.outcome is ItemDeleted)
      for affected in plan.impact {
        try items.get(affected.key) catch {
          @sdk.ClientError(f) => assert_true(f.reason is NotFound)
          e => raise e
        } noraise {
          _ => fail("fixture item should have been erased")
        }
      }
      println(
        "Synthetic book and inherited note erased. Visible impact is not exhaustive on a real library.",
      )
    })
  })
}
