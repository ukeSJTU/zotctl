///|
async fn fixture(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  assert_true(req.meth is Get)
  assert_true(req.headers.get("Zotero-API-Key") is None)
  let headers : @http.Headers = { "Zotero-Server-ID": "tag-example" }
  let cpp =
    #|{"tag":"C++","meta":{"type":0,"numItems":2}}
  let recycled =
    #|{"tag":"Old","meta":{"type":1,"numItems":1}}
  let direct =
    #|[{"key":"BKKK2345","version":4,"library":{"type":"group","id":7},"data":{"itemType":"book","tags":[{"tag":"C++"}]}}]
  let body = match req.path {
    "/api/" => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      ""
    }
    "/api/groups/7/tags" => {
      headers["Total-Results"] = "2"
      "[\{cpp},\{recycled}]"
    }
    "/api/groups/7/tags/C%2B%2B" | "/api/groups/7/items/top/tags?q=C" => {
      headers["Total-Results"] = "1"
      "[\{cpp}]"
    }
    "/api/groups/7/items" | "/api/groups/7/items/top" => {
      headers["Total-Results"] = "1"
      direct
    }
    _ => fail("unexpected example request")
  }
  headers["Last-Modified-Version"] = "5"
  conn.send_response(200, "Fixture", extra_headers=headers)
  conn.text.write(body)
  conn.end_response()
}

///|
async fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => server.run_forever(fixture))
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let directory = library.tags().list(all=true)
      let active = library.tags().list(active_only=true, all=true)
      let top = library.items().tags(top=true, query="C", all=true)
      let tag = library.tags().get("C++")
      assert_eq(directory.entries.map(entry => entry.tag), ["C++", "Old"])
      assert_eq(active.entries.map(entry => entry.tag), ["C++"])
      assert_eq(top.entries.map(entry => entry.tag), ["C++"])
      println(
        "\{tag.tag}: library count \{tag.num_items} (\{top.total} matching top-level tag)",
      )
    })
  })
}
