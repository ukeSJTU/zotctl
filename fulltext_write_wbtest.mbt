///|
async test "Z106 fulltext writes use the canonical authority for default and zero-prefixed ports" {
  for
    (base_url, authority) in [
      ("http://127.0.0.1/api/", "127.0.0.1:80"),
      ("http://127.0.0.1:0023119/api/", "127.0.0.1:23119"),
    ] {
    let id = "fulltext-canonical-authority"
    let mut writes = 0
    let client = {
      ..Client::new(base_url~),
      send: (req, _) => {
        if req.operation == "server_info" {
          return prompt_root(id)
        }
        let headers : @http.Headers = {
          "Zotero-Server-ID": id,
          "Last-Modified-Version": "41",
        }
        if req.url.has_suffix("/fulltext") {
          return { status: 404, headers, body: b"", }
        }
        {
          status: 200,
          headers,
          body: b"{\"key\":\"ABCD2345\",\"version\":41,\"library\":{\"type\":\"user\",\"id\":31},\"data\":{\"itemType\":\"attachment\",\"linkMode\":\"imported_file\",\"contentType\":\"application/pdf\"}}",
        }
      },
      open_creation: (service, req) => {
        assert_eq(service, authority)
        assert_eq(req.url, "http://\{authority}/api/users/0/fulltext")
        {
          start: () => writes += 1,
          write: _ => (),
          response: () => {
            status: 200,
            headers: { "Zotero-Server-ID": id, "Last-Modified-Version": "74" },
            body: b"",
          },
          read: () => {
            b"{\"successful\":{\"0\":{\"key\":\"ABCD2345\"}},\"unchanged\":{},\"failed\":{}}"
          },
          close: () => (),
        }
      },
    }
    let grant : Authorization = {
      server_id: ServerId(id),
      service: authority,
      key: "FixtureCanonicalGrant",
      remember: false,
      used: Ref(false),
    }
    let text = client.personal_library().fulltext()
    let plan = text.preview_write_many(
      [FulltextUpdate::new(ItemKey::parse("ABCD2345"), "new")],
      LibraryVersion(73L),
    )
    assert_true(text.write_many(plan, grant).entries[0].outcome is Written)
    assert_eq(writes, 1)
  }
}
