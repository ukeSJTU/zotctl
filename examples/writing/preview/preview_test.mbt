///|
async test "preview a child note against a synthetic local service" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let mut id = "example"
  let paths = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        assert_true(req.meth is Get)
        paths.push(req.path)
        assert_true(conn.read_all().is_empty())
        if req.path == "/api/" {
          conn.send_response(200, "Root", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Server-ID": id,
            "Zotero-Schema-Version": "44",
          })
        } else {
          conn.send_response(200, "Book", extra_headers={
            "Zotero-Server-ID": id,
            "Last-Modified-Version": "7",
          })
          conn.write(
            b"{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"book\"}}",
          )
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let items = client.personal_library().items()
    let parent = @sdk.ItemKey::parse("ABCD2345")
    let draft = @sdk.NewItem::note(Text("Summary"), parent~)
    let preview = items.preview_create(draft)
    assert_eq(preview.server_id.0, id)
    assert_true(
      preview.library is Personal &&
      preview.parent is Some(k) &&
      k.0 == parent.0 &&
      preview.parent_version is Some(v) &&
      v.0 == 7L,
    )
    assert_eq(preview.after, {
      "itemType": "note",
      "note": "<p>Summary</p>",
      "parentItem": "ABCD2345",
    })
    id = "changed"
    try items.preview_create(draft) catch {
      @sdk.ClientError(f) => {
        assert_true(f.reason is InstanceChanged)
        assert_eq(f.operation, "server_info")
      }
      e => raise e
    } noraise {
      _ => fail("instance changed")
    }
    assert_eq(paths, ["/api/", "/api/users/0/items/ABCD2345", "/api/"])
  }
}
