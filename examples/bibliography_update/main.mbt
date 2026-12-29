///|
async fn fixture(
  request : @http.RequestHeader,
  conn : @http.ServerConnection,
  stored_version : Ref[Int32],
) -> Unit {
  let id = "bibliography-update-example"
  let headers : @http.Headers = { "Zotero-Server-ID": id }
  match (request.meth, request.path) {
    (Get, "/api/") => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      conn.send_response(200, "Fixture", extra_headers=headers)
    }
    (Get, "/api/schema") => {
      headers["Zotero-Schema-Version"] = "44"
      conn.send_response(200, "Schema", extra_headers=headers)
      let schema =
        #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"DOI"}],"creatorTypes":[]}]}
      conn.text.write(schema)
    }
    (Get, "/api/users/0/items/ABCD2345" | "/api/users/13/items/ABCD2345") => {
      headers["Last-Modified-Version"] = stored_version.val.to_string()
      conn.send_response(200, "Item", extra_headers=headers)
      conn.text.write(record(stored_version.val).stringify())
    }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      conn.send_response(200, "Fixture grant", extra_headers=headers)
      conn.write(b"{\"key\":\"SyntheticUpdateGrant\",\"remember\":false}")
    }
    (Post, "/api/users/13/items") => {
      assert_eq(
        request.headers.get("Zotero-API-Key"),
        Some("SyntheticUpdateGrant"),
      )
      assert_eq(@json.parse(conn.text.read_all()), [
        { "key": "ABCD2345", "version": 7, "DOI": "" },
      ])
      assert_eq(stored_version.val, 7)
      stored_version.val = 8
      headers["Last-Modified-Version"] = "8"
      conn.send_response(200, "Receipt", extra_headers=headers)
      let receipt : Json = {
        "successful": { "0": record(8) },
        "success": { "0": "ABCD2345" },
        "unchanged": {},
        "failed": {},
      }
      conn.text.write(receipt.stringify())
    }
    _ => fail("unexpected fixture request")
  }
  conn.end_response()
}

///|
fn record(version : Int32) -> Json {
  let doi = if version == 7 { "10/fixture" } else { "" }
  {
    "key": "ABCD2345",
    "version": Json::number(version.to_double()),
    "library": { "type": "user", "id": 13 },
    "data": {
      "itemType": "journalArticle",
      "title": "Fixture article",
      "DOI": doi,
    },
  }
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let stored_version = Ref(7)
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => fixture(req, conn, stored_version))
    })
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let items = client.personal_library().items()
    let key = @sdk.ItemKey::parse("ABCD2345")
    let patch = @sdk.ItemPatch::parse("{\"DOI\":null}")
    let plan = items.preview_update(key, patch)
    assert_eq(plan.entries[0].changes, {
      "DOI": { "before": "10/fixture", "after": "" },
    })
    let result = plan
      .operation()
      .submit(authorize=() => client.authorize("Offline example"))
    guard result.entries[0].outcome is Updated(version) else {
      fail("fixture write was not confirmed")
    }
    let current = items.get(key)
    assert_eq(current.version.0, version.0)
    guard current.data is Bibliography(data) &&
      data.doi is None &&
      data.title == "Fixture article" else {
      fail("unexpected item after strict update")
    }
    println("Updated and read back \{key.0} at version \{version.0}")
  })
}
