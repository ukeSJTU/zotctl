///|
fn fixture_note(version : Int32, tags : Array[Json]) -> Json {
  {
    "key": "NATE2345",
    "version": version,
    "library": { "type": "group", "id": 7 },
    "data": {
      "itemType": "note",
      "note": "<p>Synthetic note</p>",
      "tags": tags,
    },
  }
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let automatic : Json = { "tag": "C++", "type": 1 }
  let current = Ref(fixture_note(7, [automatic]))
  let version = Ref(7)
  let name = "组会"
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((request, connection) => {
          let headers : @http.Headers = { "Zotero-Server-ID": "item-tags-demo" }
          let body = match (request.meth, request.path) {
            (Get, "/api/") => {
              headers["X-Zotero-Version"] = "10.0.11"
              headers["Zotero-API-Version"] = "3"
              headers["Zotero-Schema-Version"] = "44"
              ""
            }
            (Get, "/api/groups/7/items/NATE2345") => {
              headers["Last-Modified-Version"] = version.val.to_string()
              current.val.stringify()
            }
            (Post, "/api/local/authorize") => {
              ignore(connection.read_all())
              "{\"key\":\"SyntheticTagGrant\",\"remember\":false}"
            }
            (Post, "/api/groups/7/items") => {
              assert_eq(
                request.headers.get("Zotero-API-Key"),
                Some("SyntheticTagGrant"),
              )
              assert_eq(request.headers.get("Zotero-Write-Token"), None)
              let after : Array[Json] = [automatic, { "tag": name }]
              let expected : Json = [
                { "tags": after, "key": "NATE2345", "version": 7 },
              ]
              assert_eq(
                @utf8.decode(connection.read_all()),
                expected.stringify(),
              )
              version.val = 8
              current.val = fixture_note(8, after)
              headers["Last-Modified-Version"] = "8"
              let receipt : Json = {
                "successful": { "0": current.val },
                "success": { "0": "NATE2345" },
                "unchanged": {},
                "failed": {},
              }
              receipt.stringify()
            }
            _ => fail("Unexpected fixture request")
          }
          connection.send_response(200, "Fixture", extra_headers=headers)
          connection.text.write(body)
          connection.end_response()
        })
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let tags = client.group_library(@sdk.GroupId::parse("7")).tags()
      let key = @sdk.ItemKey::parse("NATE2345")
      let plan = tags.add_items(name, [key])
      println(plan.entries[0].changes.stringify())
      let result = plan
        .operation()
        .submit(authorize=() => client.authorize("Tag example"))
      assert_true(result.entries[0].outcome is Updated(v) && v.0 == 8L)
      let repeat = tags.add_items(name, [key]).operation().submit()
      assert_true(repeat.entries[0].outcome is Unchanged)
      println("Direct tag saved; repeating the add needed no authorization")
    })
  })
}
