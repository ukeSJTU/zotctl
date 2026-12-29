///|
async test "submit a mixed note batch only to the synthetic service" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let requests = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        requests.push(req.path)
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "Zotero-Server-ID": "example-batch",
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
            conn.write(b"{\"key\":\"ExampleOnly\",\"remember\":false}")
          }
          "/api/users/0/items/ABCD2345" => {
            assert_true(req.meth is Get)
            assert_true(req.headers.get("Zotero-API-Key") is None)
            conn.send_response(200, "Parent", extra_headers=headers)
            conn.write(
              b"{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"book\",\"title\":\"Example book\"}}",
            )
          }
          "/api/users/0/items" => {
            assert_true(
              req.meth is Post &&
              req.headers.get("Zotero-API-Key") == Some("ExampleOnly"),
            )
            assert_eq(@json.parse(@utf8.decode(body)), [
              { "itemType": "note", "note": "<p>Summary</p>" },
              {
                "itemType": "note",
                "note": "<p>Quote &amp; page</p>",
                "parentItem": "ABCD2345",
              },
              {
                "itemType": "note",
                "note": "<p>Quote &amp; page</p>",
                "parentItem": "ABCD2345",
              },
            ])
            conn.send_response(200, "Mixed report", extra_headers=headers)
            conn.write(
              b"{\"success\":{\"0\":\"EFGH2345\"},\"successful\":{\"0\":{\"key\":\"EFGH2345\",\"version\":2,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Summary</p>\"}}},\"unchanged\":{},\"failed\":{\"1\":{\"key\":\"\",\"code\":400,\"message\":\"Fixture failure\"}}}",
            )
          }
          path if path.has_prefix("/api/users/0/items?start=0&") => {
            assert_true(req.meth is Get)
            assert_true(
              req.headers.get("Zotero-API-Key") is None &&
              req.headers.get("Zotero-Write-Token") is None,
            )
            headers["Total-Results"] = "1"
            conn.send_response(200, "Evidence", extra_headers=headers)
            conn.write(
              b"[{\"key\":\"FGHJ2345\",\"version\":3,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"<p>Quote &amp; page</p>\",\"parentItem\":\"ABCD2345\"}}]",
            )
          }
          _ => fail("unexpected request")
        }
        conn.end_response()
      })
    }
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let items = client.personal_library().items()
    let summary = @sdk.NewItem::note(Text("Summary"))
    let child = @sdk.NewItem::note(
      Text("Quote & page"),
      parent=@sdk.ItemKey::parse("ABCD2345"),
    )
    let batch = items.create_batch([summary, child, child])
    assert_true(batch.outcomes() is None && requests.is_empty())
    let grant = client.authorize("Synthetic writing example")
    guard batch.submit(grant)
      is [Created(key, version), Failed(400), Unknown(u)] else {
      fail("expected one success, one failure, and one unknown")
    }
    assert_true(key.0 == "EFGH2345" && version.0 == 2L)
    assert_true(
      u.index == 2 && u.checked_complete && u.response_keys.is_empty(),
    )
    assert_eq(u.candidates.map(key => key.0), ["FGHJ2345"])
    assert_eq(requests[:6].to_owned(), [
      "/api/", "/api/local/authorize", "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
      "/api/",
    ])
    assert_eq(requests.length(), 7)
  }
}
