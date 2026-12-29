///|
async test "submit 51 notes in two explicit chunks to a synthetic service" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let requests = []
  let tokens = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        requests.push(req.path)
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "example-many",
          "Zotero-API-Version": "3",
          "X-Zotero-Version": "10.0.11",
          "Zotero-Schema-Version": "44",
          "Last-Modified-Version": "7",
        }
        let body = conn.read_all()
        match req.path {
          "/api/" => {
            assert_true(req.meth is Get)
            conn.send_response(200, "Discovery", extra_headers=headers)
          }
          "/api/local/authorize" => {
            assert_true(req.meth is Post)
            conn.send_response(200, "Permission", extra_headers=headers)
            conn.write(b"{\"key\":\"ExampleOnly\",\"remember\":true}")
          }
          "/api/users/0/items" => {
            assert_true(
              req.meth is Post &&
              req.headers.get("Zotero-API-Key") == Some("ExampleOnly"),
            )
            tokens.push(req.headers.get("Zotero-Write-Token").unwrap())
            let first = tokens.length() == 1
            let note = if first { "<p>Example</p>" } else { "<p>Last note</p>" }
            let count = if first { 50 } else { 1 }
            assert_eq(
              @json.parse(@utf8.decode(body)),
              Json::array(
                Array::make(count, { "itemType": "note", "note": note }),
              ),
            )
            let success : Map[String, Json] = Map([])
            let successful : Map[String, Json] = Map([])
            for i in 0..<count {
              let key = if first {
                "EXAMPL" + (i / 8 + 2).to_string() + (i % 8 + 2).to_string()
              } else {
                "LAST2345"
              }
              success[i.to_string()] = Json::string(key)
              successful[i.to_string()] = {
                "key": key,
                "version": 7,
                "library": { "type": "user", "id": 0 },
                "data": { "itemType": "note", "note": note },
              }
            }
            let report : Json = {
              "success": Json::object(success),
              "successful": Json::object(successful),
              "failed": {},
              "unchanged": {},
            }
            conn.send_response(200, "Report", extra_headers=headers)
            conn.write(@utf8.encode(report.stringify()))
          }
          _ => fail("unexpected request")
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let drafts = Array::make(50, @sdk.NewItem::note(Text("Example")))
    drafts.push(@sdk.NewItem::note(Text("Last note")))
    let operation = client.personal_library().items().create_many(drafts)
    assert_true(requests.is_empty())
    let grant = client.authorize("Synthetic writing example")
    guard grant.remember else {
      fail("fixture must grant remembered permission")
    }
    let starts = []
    while operation.next_index() is Some(start) {
      starts.push(start)
      operation.submit_next(grant)
      let snapshot = operation.outcomes()
      // Stop if any dispatched position needs attention; never resend it.
      if snapshot
        .iter()
        .any(out => out is Some(Failed(_) | Rejected(_) | Unknown(_))) {
        break
      }
      if start == 0 {
        assert_true(
          snapshot[49] is Some(Created(k, _)) &&
          k.0 == "EXAMPL83" &&
          snapshot[50] is None,
        )
        assert_eq(tokens.length(), 1)
      }
    }
    assert_eq(starts, [0, 50])
    let snapshot = operation.outcomes()
    assert_eq(snapshot.length(), 51)
    assert_true(
      snapshot[49] is Some(Created(a, _)) &&
      a.0 == "EXAMPL83" &&
      snapshot[50] is Some(Created(b, _)) &&
      b.0 == "LAST2345",
    )
    assert_true(operation.next_index() is None)
    assert_eq(requests, [
      "/api/", "/api/local/authorize", "/api/", "/api/users/0/items", "/api/", "/api/users/0/items",
    ])
    assert_true(tokens.length() == 2 && tokens[0] != tokens[1])
  }
}
