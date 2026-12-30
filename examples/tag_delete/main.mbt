///|
async fn serve_tag_delete(
  removed : Ref[Bool],
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  let headers : @http.Headers = { "Zotero-Server-ID": "tag-delete-example" }
  let (status, body) = match (req.meth, req.path) {
    (Get, "/api/") => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      (200, "")
    }
    (Get, "/api/groups/7/tags") => {
      let rows : Array[Json] = [
        { "tag": "Keep", "meta": { "type": 0, "numItems": 3 } },
      ]
      if !removed.val {
        rows.push({ "tag": "C++", "meta": { "type": 1, "numItems": 2 } })
      }
      headers["Total-Results"] = rows.length().to_string()
      headers["Last-Modified-Version"] = if removed.val { "11" } else { "10" }
      (200, Json::array(rows).stringify())
    }
    (Post, "/api/local/authorize") => {
      ignore(conn.read_all())
      (200, "{\"key\":\"ExampleTagDeleteGrant\",\"remember\":false}")
    }
    (Delete, "/api/groups/7/tags?tag=C%2B%2B") => {
      assert_false(removed.val)
      assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("10"))
      assert_eq(
        req.headers.get("Zotero-API-Key"),
        Some("ExampleTagDeleteGrant"),
      )
      assert_eq(conn.read_all(), b"")
      removed.val = true
      headers["Last-Modified-Version"] = "11"
      (204, "")
    }
    _ => fail("unexpected synthetic request")
  }
  conn.send_response(status, "Fixture", extra_headers=headers)
  if !body.is_empty() {
    conn.text.write(body)
  }
}

///|
fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let removed = Ref(false)
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => {
        server.run_forever((req, conn) => serve_tag_delete(removed, req, conn))
      })
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let tags = client.group_library(@sdk.GroupId::parse("7")).tags()
      let preview = tags.delete(["C++", "C++"])
      assert_eq(preview.entries[1].duplicate_of, Some(0))
      let count = preview.entries[0].statistics[0].num_items
      println("C++: service-reported numItems = \{count}")
      let result = preview
        .operation()
        .submit(authorize=() => client.authorize("Synthetic example"))
      assert_true(result.outcome is TagDeleteCompleted)
      println("DELETE request completed; no individual deletion is confirmed.")
      let current = tags.list(all=true)
      assert_eq(current.entries.map(row => row.tag), ["Keep"])
      println("Independent catalogue read: only Keep is listed.")
    })
  })
}
