///|
const ITEM = "/api/groups/42/items/ABCD2345"

///|
async fn fixture(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
  stored : Ref[(Int32, Json)?],
) -> Unit {
  let headers : @http.Headers = { "Zotero-Server-ID": "keyed-items-example" }
  match (req.meth, req.path) {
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
    (Get, "/api/groups/42/items?includeTrashed=1&format=versions") => {
      let versions : Json = match stored.val {
        Some((version, _)) => {
          headers["Total-Results"] = "1"
          headers["Last-Modified-Version"] = version.to_string()
          { "ABCD2345": version }
        }
        None => {
          headers["Total-Results"] = "0"
          headers["Last-Modified-Version"] = "7"
          {}
        }
      }
      conn.send_response(200, "Versions", extra_headers=headers)
      conn.text.write(versions.stringify())
    }
    (Get, ITEM) =>
      match stored.val {
        None => conn.send_response(404, "Missing key", extra_headers=headers)
        Some((version, data)) => {
          headers["Last-Modified-Version"] = version.to_string()
          conn.send_response(200, "Item", extra_headers=headers)
          let record : Json = {
            "key": "ABCD2345",
            "version": version,
            "data": data,
            "library": { "type": "group", "id": 42 },
          }
          conn.text.write(record.stringify())
        }
      }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      conn.send_response(200, "Fixture grant", extra_headers=headers)
      conn.text.write("{\"key\":\"SyntheticExampleGrant\",\"remember\":false}")
    }
    (Put, ITEM) => {
      assert_true(stored.val is None)
      let data = @json.parse(conn.text.read_all())
      guard data is Object(fields) else { fail("expected keyed PUT object") }
      assert_eq(fields.get("version"), Some(Json::number(0.0)))
      fields.remove("version")
      stored.val = Some((8, Json::object(fields)))
      headers["Last-Modified-Version"] = "8"
      conn.send_response(204, "No content", extra_headers=headers)
    }
    (Patch, ITEM) => {
      let change = @json.parse(conn.text.read_all())
      assert_eq(change, { "title": "Revised title", "version": 8 })
      guard stored.val is Some((8, Object(fields))) else {
        fail("expected original item")
      }
      fields["title"] = "Revised title"
      stored.val = Some((9, Json::object(fields)))
      headers["Last-Modified-Version"] = "9"
      conn.send_response(204, "No content", extra_headers=headers)
    }
    _ => fail("unexpected synthetic request")
  }
  conn.end_response()
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let stored = Ref(None)
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => fixture(req, conn, stored))
    })
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let items = client.group_library(@sdk.GroupId::parse("42")).items()
    let key = @sdk.ItemKey::parse("ABCD2345")
    let draft = @sdk.NewItem::journal_article({
      "title": "Fixture article",
      "DOI": "10.1000/fixture",
    })
    let replace = items.put_or_create(
      key,
      AllowItemReplacementAndCreation,
      draft,
    )
    assert_true(replace.original_version is None)
    let grant = client.authorize("Offline example")
    let result = replace.operation().submit(grant~)
    assert_true(result.outcome is Completed(_))
    let patch = @sdk.ItemPatch::parse("{\"title\":\"Revised title\"}")
    let edit = items.patch_or_create(key, AllowItemCreation, patch)
    assert_false(edit.may_create)
    let grant = client.authorize("Offline example")
    let result = edit.operation().submit(grant~)
    assert_true(result.outcome is Completed(_))
    let current = items.get(key)
    guard current.data is Bibliography(data) &&
      data.title == "Revised title" &&
      data.doi == Some("10.1000/fixture") else {
      fail("unexpected record after keyed writes")
    }
    println("Read back \{key.0} at object version \{current.version.0}")
  })
}
