///|
async test "explicitly authorize and submit a previewed replacement" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let methods = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        let body = conn.read_all()
        methods.push((req.meth, req.path))
        match (req.meth, req.path) {
          (Get, "/api/") => conn.send_response(200, "Root", extra_headers={
            "X-Zotero-Version": "10.0.11", "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44", "Zotero-Server-ID": "note-submit-example",
          })
          (Get, "/api/users/0/items/ABCD2345") => {
            conn.send_response(200, "Note", extra_headers={
              "Zotero-Server-ID": "note-submit-example", "Last-Modified-Version": "7",
            })
            conn.write(b"{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Summary</p>\"}}")
          }
          (Post, "/api/local/authorize") => {
            conn.send_response(200, "Allowed", extra_headers={ "Zotero-Server-ID": "note-submit-example" })
            conn.write(b"{\"key\":\"ExampleOnlySecret\",\"remember\":false}")
          }
          (Post, "/api/users/0/items") => {
            assert_true(req.headers.get("Zotero-API-Key") == Some("ExampleOnlySecret"))
            let patch = @json.parse(@utf8.decode(body))
            assert_eq(patch, [{ "key": "ABCD2345", "version": 7, "note": "<p>Summary &amp; next steps</p>" }])
            conn.send_response(200, "Report", extra_headers={
              "Zotero-Server-ID": "note-submit-example", "Last-Modified-Version": "10",
            })
            conn.write(b"{\"successful\":{\"0\":{\"key\":\"ABCD2345\",\"version\":8,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Summary &amp; next steps</p>\"}}},\"success\":{\"0\":\"ABCD2345\"},\"unchanged\":{},\"failed\":{}}")
          }
          _ => fail("unexpected request")
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let notes = client.personal_library().notes()
    let key = @sdk.ItemKey::parse("ABCD2345")
    let preview = notes.preview_update(key, Text("Summary & next steps"))
    assert_true(preview.changed)
    let operation = notes.update(preview)
    assert_true(operation.outcome() is None)
    let grant = client.authorize("Zotctl loopback example")
    guard operation.submit(grant) is Updated(version) else { fail("expected confirmed update") }
    assert_eq(version.0, 8L)
    assert_true(operation.outcome() is Some(Updated(saved)) && saved.0 == 8L)
    assert_eq(methods.map(entry => entry.1), [
      "/api/", "/api/users/0/items/ABCD2345", "/api/local/authorize",
      "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
    ])
  }
}
