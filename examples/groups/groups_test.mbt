///|
async test "independent Native SDK consumer reads two group pages" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let paths = []
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true) <| () => {
        server.run_forever() <| ((req, conn) => {
          assert_true(req.meth is Get)
          paths.push(req.path)
          match req.path {
            "/api/" =>
              conn.send_response(200, "OK", extra_headers={
                "X-Zotero-Version": "10.0.11",
                "Zotero-API-Version": "3",
                "Zotero-Schema-Version": "44",
                "Zotero-Server-ID": "groups-example",
              })
            "/api/users/0/groups?start=0&limit=1"
            | "/api/users/0/groups?start=1&limit=1" => {
              assert_eq(
                req.headers.get("Zotero-Server-ID"),
                Some("groups-example"),
              )
              let id = if req.path.contains("start=0&") {
                "9007199254740993"
              } else {
                "7"
              }
              conn.send_response(200, "OK", extra_headers={
                "Total-Results": "2",
              })
              conn.text.write(
                "[{\"id\":\{id},\"version\":2,\"data\":{\"id\":\{id},\"version\":2,\"name\":\"Sample group\"}}]",
              )
            }
            _ => fail("unexpected group example request")
          }
          conn.end_response()
        })
      }
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let first = client.list_groups(limit=1)
      guard first.entries is [first_entry] else {
        fail("expected one group on the first page")
      }
      let id : @sdk.GroupId = first_entry.id
      assert_eq(id.0, @sdk.GroupId::parse("9007199254740993").0)
      assert_eq(first_entry.server_id.0, "groups-example")
      guard first.next_start is Some(start) else { fail("expected next page") }
      let second = client.list_groups(start~, limit=1)
      guard second.entries is [second_entry] else {
        fail("expected one group on the second page")
      }
      assert_eq(second_entry.id.0, 7L)
      assert_eq(second_entry.server_id.0, "groups-example")
      assert_eq(second.next_start, None)
      assert_eq(paths, [
        "/api/", "/api/users/0/groups?start=0&limit=1", "/api/users/0/groups?start=1&limit=1",
      ])
    }
  })
}
