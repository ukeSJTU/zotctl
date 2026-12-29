///|
async fn fixture(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  assert_true(req.meth is Get)
  assert_true(req.headers.get("Zotero-API-Key") is None)
  let headers : @http.Headers = { "Zotero-Server-ID": "collections-example" }
  let root =
    #|{"key":"RTTT2345","version":5,"library":{"type":"user","id":47},"data":{"name":"Research","parentCollection":false}}
  let child =
    #|{"key":"CHLD2345","version":6,"library":{"type":"user","id":47},"data":{"name":"Transformer","parentCollection":"RTTT2345"}}
  let item =
    #|{"key":"BKKK2345","version":8,"library":{"type":"user","id":47},"data":{"itemType":"book","title":"Synthetic reference","collections":["CHLD2345"]}}
  let body = match req.path {
    "/api/" => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      ""
    }
    "/api/users/0/collections?start=0&limit=100" => {
      headers["Total-Results"] = "2"
      headers["Last-Modified-Version"] = "10"
      "[\{root},\{child}]"
    }
    "/api/users/0/collections/RTTT2345" => {
      headers["Last-Modified-Version"] = "5"
      root
    }
    "/api/users/0/collections/CHLD2345" => {
      headers["Last-Modified-Version"] = "6"
      child
    }
    "/api/users/0/collections/CHLD2345/items/top?start=0&limit=20" => {
      headers["Total-Results"] = "1"
      headers["Last-Modified-Version"] = "10"
      "[\{item}]"
    }
    _ => fail("unexpected example request")
  }
  conn.send_response(200, "Fixture", extra_headers=headers)
  conn.text.write(body)
  conn.end_response()
}

///|
async fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true, () => server.run_forever(fixture))
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let collections = client.personal_library().collections()
      let selector : @sdk.CollectionSelector = Path(["Research", "Transformer"])
      let collection = collections.resolve(selector)
      let members = collections.items(selector, top=true)
      assert_eq(collection.key.0, "CHLD2345")
      assert_eq(members.entries.map(item => item.key.0), ["BKKK2345"])
      println(
        "Research/Transformer (\{collection.key.0}): \{members.entries[0].key.0}",
      )
    }
  })
}
