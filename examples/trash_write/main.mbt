///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let key = @sdk.ItemKey::parse("NATE2345")
  let version = Ref(7)
  let deleted = Ref(false)
  fn snapshot() -> Json {
    let data : Map[String, Json] = {
      "itemType": "note",
      "note": "<p>Synthetic example</p>",
      "tags": Json::array([]),
      "collections": Json::array([]),
      "relations": Json::object(Map([])),
    }
    if deleted.val {
      data["deleted"] = Json::boolean(true)
    }
    {
      "key": key.0,
      "version": version.val,
      "library": { "type": "user", "id": 0 },
      "data": Json::object(data),
    }
  }
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          let headers : @http.Headers = {
            "Zotero-Server-ID": "trash-example",
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
          }
          let body = match (req.meth, req.path) {
            (Get, "/api/") => ""
            (Get, "/api/users/0/items/NATE2345") => {
              headers["Last-Modified-Version"] = version.val.to_string()
              snapshot().stringify()
            }
            (Get, "/api/users/0/items?includeTrashed=1&format=versions") => {
              headers["Total-Results"] = "1"
              headers["Last-Modified-Version"] = version.val.to_string()
              ({ "NATE2345": version.val } : Json).stringify()
            }
            (Post, "/api/local/authorize") => {
              ignore(conn.read_all())
              ({ "key": "SyntheticExampleGrant", "remember": false } : Json).stringify()
            }
            (Post, "/api/users/0/items") => {
              assert_eq(
                req.headers.get("Zotero-API-Key"),
                Some("SyntheticExampleGrant"),
              )
              assert_eq(@json.parse(conn.text.read_all()), [
                {
                  "key": key.0,
                  "version": version.val,
                  "deleted": !deleted.val,
                },
              ])
              deleted.val = !deleted.val
              version.val += 1
              headers["Last-Modified-Version"] = version.val.to_string()
              (
                {
                  "successful": { "0": snapshot() },
                  "success": { "0": key.0 },
                  "unchanged": {},
                  "failed": {},
                } : Json).stringify()
            }
            _ => fail("Unexpected example request")
          }
          conn.send_response(200, "Synthetic", extra_headers=headers)
          conn.text.write(body)
          conn.end_response()
        })
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let items = client.personal_library().items()
      let trash = items.trash(key)
      assert_true(trash.entries[0].disposition is ChangeDirectFlag)
      let sent = trash
        .operation()
        .submit(authorize=() => client.authorize("Offline example"))
      assert_true(sent.entries[0].outcome is Updated(_))
      assert_true(items.get(key).raw is { "data": { "deleted": True, .. }, .. })
      println("\{key.0}: set direct trash flag")
      let restore = items.restore(key)
      let sent = restore
        .operation()
        .submit(authorize=() => client.authorize("Offline example"))
      assert_true(sent.entries[0].outcome is Updated(_))
      assert_true(
        items.get(key).raw is { "data": { "deleted"? : None, .. }, .. },
      )
      println("\{key.0}: cleared direct trash flag")
    })
  })
}
