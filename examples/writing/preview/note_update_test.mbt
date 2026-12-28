///|
async test "preview unchanged and changed note bodies without writing" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let paths = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        assert_true(req.meth is Get)
        assert_true(conn.read_all().is_empty())
        paths.push(req.path)
        match req.path {
          "/api/" =>
            conn.send_response(200, "Root", extra_headers={
              "X-Zotero-Version": "10.0.11",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": "44",
              "Zotero-Server-ID": "example",
            })
          "/api/users/0/items/ABCD2345" => {
            assert_eq(req.headers.get("Zotero-Server-ID"), Some("example"))
            conn.send_response(200, "Note", extra_headers={
              "Zotero-Server-ID": "example",
              "Last-Modified-Version": "7",
            })
            conn.write(
              b"{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Summary</p>\"}}",
            )
          }
          _ => fail("unexpected path")
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let notes = client.personal_library().notes()
    let key = @sdk.ItemKey::parse("ABCD2345")
    let same = notes.preview_update(key, Html("<p>Summary</p>"))
    assert_false(same.changed)
    assert_eq(same.key.0, "ABCD2345")
    assert_eq(same.before, "<p>Summary</p>")
    assert_eq(same.after, "<p>Summary</p>")
    let updated = notes.preview_update(key, Text("Summary & next steps"))
    assert_true(updated.changed)
    assert_eq(updated.key.0, "ABCD2345")
    assert_eq(updated.before, "<p>Summary</p>")
    assert_eq(updated.after, "<p>Summary &amp; next steps</p>")
    assert_eq(paths, [
      "/api/", "/api/users/0/items/ABCD2345", "/api/", "/api/users/0/items/ABCD2345",
    ])
  }
}
