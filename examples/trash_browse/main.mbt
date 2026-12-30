///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let library : Json = { "type": "group", "id": 7 }
  let rows : Json = [
    {
      "key": "BAAK2345",
      "version": 10,
      "library": library,
      "data": { "itemType": "book", "deleted": true, "tags": [] },
    },
    {
      "key": "NATE2345",
      "version": 8,
      "library": library,
      "data": {
        "itemType": "note",
        "parentItem": "BAAK2345",
        "tags": [{ "tag": "reading & notes" }],
      },
    },
  ]
  let tags : Json = [
    { "tag": "reading & notes", "meta": { "type": 0, "numItems": 12 } },
  ]
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => {
          assert_true(req.meth is Get)
          for
            name in [
              "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
            ] {
            assert_eq(req.headers.get(name), None)
          }
          let headers : @http.Headers = { "Zotero-Server-ID": "trash-example" }
          let body = match req.path {
            "/api/" => {
              headers["X-Zotero-Version"] = "10.0.11"
              headers["Zotero-API-Version"] = "3"
              headers["Zotero-Schema-Version"] = "44"
              ""
            }
            "/api/groups/7/items/trash?start=0&limit=100&sort=dateModified&direction=desc" => {
              headers["Total-Results"] = "2"
              headers["Last-Modified-Version"] = "10"
              rows.stringify()
            }
            "/api/groups/7/items/trash/tags" => {
              headers["Total-Results"] = "1"
              headers["Last-Modified-Version"] = "10"
              tags.stringify()
            }
            _ => fail("Unexpected fixture request")
          }
          conn.send_response(200, "Synthetic", extra_headers=headers)
          conn.text.write(body)
          conn.end_response()
        })
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let items = client.group_library(@sdk.GroupId::parse("7")).items()
      let page = items.list_trash(all=true)
      assert_eq(page.entries.map(entry => entry.item.key.0), [
        "BAAK2345", "NATE2345",
      ])
      for entry in page.entries {
        let explanation = match entry.source {
          Direct => "directly deleted"
          Inherited(key) => "inherits from " + key.0
        }
        println("\{entry.item.key.0}: \{explanation}")
      }
      let tag_page = items.trash_tags()
      assert_eq(tag_page.entries[0].num_items, 12L)
      println(
        "\{tag_page.entries[0].tag}: reported count \{tag_page.entries[0].num_items}",
      )
    })
  })
}
