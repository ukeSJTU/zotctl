///|
async test "submit one note only to the synthetic service" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let paths = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        paths.push(req.path)
        let body = conn.read_all()
        conn.send_response(200, "Synthetic", extra_headers={
          "Zotero-Server-ID": "example",
          "Zotero-API-Version": "3",
          "X-Zotero-Version": "10.0.11",
          "Zotero-Schema-Version": "44",
          "Last-Modified-Version": "9",
        })
        match req.path {
          "/api/" => assert_true(req.meth is Get)
          "/api/local/authorize" =>
            conn.write(b"{\"key\":\"ExampleOnly\",\"remember\":false}")
          "/api/users/0/items" => {
            assert_true(req.meth is Post)
            assert_true(
              req.headers.get("Zotero-API-Key") == Some("ExampleOnly"),
            )
            assert_eq(@json.parse(@utf8.decode(body)), [
              { "itemType": "note", "note": "<p>Example</p>" },
            ])
            conn.write(
              b"{\"success\":{\"0\":\"ABCD2345\"},\"successful\":{\"0\":{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Example</p>\"}}},\"unchanged\":{},\"failed\":{}}",
            )
          }
          _ => fail("unexpected request")
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let draft = @sdk.NewItem::note(Text("Example"))
    let op = client.personal_library().items().create(draft)
    let grant = client.authorize("Example")
    assert_true(
      op.submit(grant) is Created(key, version) &&
      key.0 == "ABCD2345" &&
      version.0 == 7L,
    )
    assert_eq(paths, [
      "/api/", "/api/local/authorize", "/api/", "/api/users/0/items",
    ])
  }
}
