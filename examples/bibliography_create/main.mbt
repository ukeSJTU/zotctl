///|
fn fixed_draft() -> @sdk.NewItem raise {
  @sdk.NewItem::journal_article({ "title": "Example article", "volume": "12" })
}

///|
async fn dynamic_draft(client : @sdk.Client) -> @sdk.NewItem {
  let data =
    #|{"itemType":"case","title":"Example v. Sample","localField":"Fixture value"}
  client.schema().new_item(data)
}

///|
async fn submit_and_read(
  items : @sdk.Items,
  grant : @sdk.Authorization,
  draft : @sdk.NewItem,
) -> Unit {
  let preview = items.preview_create(draft)
  assert_eq(preview.after, draft.to_json())
  guard items.create(draft).submit(grant) is Created(key, version) else {
    fail("synthetic write was not confirmed")
  }
  let item = items.get(key)
  assert_eq(item.version.0, version.0)
  assert_true(item.data is Bibliography(_))
  match (item.library, preview.library) {
    (Personal, Personal) => ()
    (Group(actual), Group(selected)) => assert_eq(actual.0, selected.0)
    _ => fail("read-back changed libraries")
  }
  println("Created and read back \{item.item_type}: \{key.0}")
}

///|
async fn fixture(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let headers : @http.Headers = {
    "X-Zotero-Version": "10.0.11",
    "Zotero-API-Version": "3",
    "Zotero-Schema-Version": "44",
    "Zotero-Server-ID": "create-example",
  }
  match (req.meth, req.path) {
    (Get, "/api/") => conn.send_response(200, "Root", extra_headers=headers)
    (Get, "/api/schema") => {
      conn.send_response(200, "Schema", extra_headers=headers)
      let schema =
        #|{"version":44,"itemTypes":[{"itemType":"journalArticle","fields":[{"field":"title"},{"field":"volume"}],"creatorTypes":[]},{"itemType":"case","fields":[{"field":"caseName","baseField":"title"},{"field":"localField"}],"creatorTypes":[]}]}
      conn.text.write(schema)
    }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      conn.send_response(200, "Grant", extra_headers=headers)
      conn.write(b"{\"key\":\"SyntheticExampleGrant\",\"remember\":true}")
    }
    (Post, "/api/users/0/items" | "/api/groups/7/items")
    | (Get, "/api/users/0/items/ABCD2345" | "/api/groups/7/items/ABCD2345") => {
      let group = req.path.has_prefix("/api/groups/")
      let library : Json = if group {
        { "type": "group", "id": 7 }
      } else {
        { "type": "user", "id": 13 }
      }
      let data : Json = if group {
        {
          "itemType": "case",
          "caseName": "Example v. Sample",
          "localField": "Fixture value",
        }
      } else {
        {
          "itemType": "journalArticle",
          "title": "Example article",
          "volume": "12",
        }
      }
      let record : Json = {
        "key": "ABCD2345",
        "version": 7,
        "library": library,
        "data": data,
      }
      headers["Last-Modified-Version"] = "7"
      let response = if req.meth is Post {
        assert_eq(
          req.headers.get("Zotero-API-Key"),
          Some("SyntheticExampleGrant"),
        )
        assert_true(req.headers.get("Zotero-Write-Token") is Some(_))
        assert_eq(
          @json.parse(@utf8.decode(conn.read_all())),
          Json::array([data]),
        )
        (
          {
            "successful": { "0": record },
            "success": { "0": "ABCD2345" },
            "failed": {},
            "unchanged": {},
          } : Json)
      } else {
        assert_true(req.headers.get("Zotero-API-Key") is None)
        record
      }
      conn.send_response(200, "Item", extra_headers=headers)
      conn.text.write(response.stringify())
    }
    _ => fail("unexpected synthetic request")
  }
  conn.end_response()
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_timeout(8000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(no_wait=true, () => server.run_forever(fixture))
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let grant = client.authorize("Bibliography example")
      submit_and_read(client.personal_library().items(), grant, fixed_draft())
      let items = client.group_library(@sdk.GroupId::parse("7")).items()
      submit_and_read(items, grant, dynamic_draft(client))
    })
  })
}
