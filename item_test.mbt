///|
async fn with_items(
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Items, Array[@http.RequestHeader]) -> Unit,
  id~ : String = "fixture-01",
  root~ : Int32 = 200,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let requests = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        requests.push(req)
        if req.path == "/api/" {
          conn.send_response(root, "Service", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "Zotero-Server-ID": id,
          })
        } else {
          respond(req, conn)
        }
        conn.end_response()
      })
    }
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api/",
    )
    run(client.personal_library().items(), requests)
  }
}

///|
async fn book(
  _req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  conn.send_response(200, "OK", extra_headers={ "Last-Modified-Version": "7" })
  conn.write(
    b"{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"book\",\"title\":\"Fixture Alpha\"}}",
  )
}

///|
async test "Z037 personal detail pins service and preserves object identity" {
  with_items(book, (items, requests) => {
    assert_true(requests.is_empty())
    let key = @zotctl.ItemKey::parse("ABCD2345")
    let item = items.get(key)
    assert_eq(requests.length(), 2)
    let req = requests[1]
    assert_true(req.meth is Get)
    assert_eq(req.path, "/api/users/0/items/ABCD2345")
    assert_eq(req.headers.get("Zotero-Server-ID"), Some("fixture-01"))
    assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
    assert_true(req.headers.get("If-Modified-Since-Version") is None)
    assert_true(req.headers.get("Zotero-API-Key") is None)
    assert_eq(item.key.0, "ABCD2345")
    assert_eq(item.server_id.0, "fixture-01")
    assert_true(item.library is Personal)
    assert_eq(item.version.0, 7L)
    assert_true(item.raw is { "data": { "title": "Fixture Alpha", .. }, .. })
  })
}

///|
test "Z037 reject invalid keys locally" {
  for
    s in [
      "", "ABCD234", "ABCD23456", "ABCD2340", "ABCD2341", "ABCD234O", "abcd2345",
      "../item?", "ABCD234/",
    ] {
    try @zotctl.ItemKey::parse(s) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("accepted invalid key")
    }
  }
  assert_eq(@zotctl.ItemKey::parse("IJKL6789").0, "IJKL6789")
}

///|
async test "Z037 repeated details reuse the original service binding" {
  with_items(book, (items, requests) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    ignore(items.get(key))
    ignore(items.get(key))
    assert_eq(requests.map(r => r.path), [
      "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/ABCD2345",
    ])
  })
}

///|
async fn expect_failure(read : async () -> Unit) -> @zotctl.Failure {
  try read() catch {
    @zotctl.ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("unexpected success")
  }
}

///|
async test "Z037 resource errors differ from service failures" {
  for status in [404, 401, 501, 412, 403, 302, 304] {
    with_items((_, conn) => conn.send_response(status, "Test"), (
      items,
      requests,
    ) => {
      let f = expect_failure(() => {
        ignore(items.get(@zotctl.ItemKey::parse("ABCD2345")))
      })
      assert_eq(f.operation, "items.get")
      assert_true(
        match status {
          404 => f.reason is NotFound
          401 => f.reason is AuthRequired
          501 => f.reason is UnsupportedVersion
          412 => f.reason is InstanceChanged
          304 => f.reason is InvalidResponse
          _ => f.reason is HttpError
        },
      )
      assert_eq(f.http_status, Some(status))
      assert_eq(requests.length(), 2)
    })
  }
}

///|
async test "Z037 header conflict precedes status, retry and body" {
  for status in [503, 304, 200] {
    with_items(
      (_, conn) => {
        conn.send_response(status, "Test", extra_headers={
          "Zotero-Server-ID": "different",
        })
      },
      (items, requests) => {
        let f = expect_failure(() => {
          ignore(items.get(@zotctl.ItemKey::parse("ABCD2345")))
        })
        assert_true(f.reason is InstanceChanged)
        assert_eq(f.http_status, Some(status))
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z037 resource retry stays on same instance" {
  let mut attempts = 0
  with_items(
    (req, conn) => {
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "Busy", extra_headers={ "Retry-After": "0" })
      } else {
        book(req, conn)
      }
    },
    (items, requests) => {
      ignore(items.get(@zotctl.ItemKey::parse("ABCD2345")))
      assert_eq(requests.length(), 3)
      assert_eq(requests[2].headers.get("Zotero-Server-ID"), Some("fixture-01"))
    },
  )
}

///|
async fn object_reply(
  conn : @http.ServerConnection,
  data : Json,
  version~ : Int32 = 7,
) -> Unit {
  let raw : Json = {
    "key": "ABCD2345",
    "version": version,
    "library": { "type": "user", "id": 123 },
    "data": data,
  }
  conn.send_response(200, "OK", extra_headers={
    "Last-Modified-Version": version.to_string(),
  })
  conn.text.write(raw.stringify())
}

///|
async test "Z037 bibliographic fields and creator forms" {
  let data : Json = {
    "itemType": "journalArticle",
    "title": "Evidence",
    "date": "May 2024",
    "creators": [
      { "creatorType": "author", "firstName": "Alex", "lastName": "Example" },
      { "creatorType": "editor", "name": "Lab" },
    ],
    "url": "https://example.org",
    "abstractNote": "Abstract",
    "tags": [{ "tag": "Alpha", "type": 1 }],
    "collections": ["EFGH5678"],
    "future": { "v": 2 },
  }
  with_items((_, conn) => object_reply(conn, data), (items, _) => {
    let item = items.get(@zotctl.ItemKey::parse("ABCD2345"))
    guard item.data is Bibliography(b) else { fail("expected article") }
    assert_eq(b.title, "Evidence")
    assert_eq(b.date, "May 2024")
    assert_eq(b.doi, None)
    assert_eq(b.url, "https://example.org")
    assert_eq(b.abstract_note, "Abstract")
    assert_eq(b.tags, ["Alpha"])
    assert_eq(b.collections.length(), 1)
    assert_eq(b.creators.length(), 2)
    assert_eq(b.collections[0].0, "EFGH5678")
    assert_true(b.creators[0] is Person("author", "Alex", "Example"))
    assert_true(b.creators[1] is Institution("editor", "Lab"))
    assert_true(item.raw is { "data": { "future": { "v": 2, .. }, .. }, .. })
  })
}

///|
async test "Z037 book, three non-bibliographic types and future records" {
  for kind in ["book", "note", "attachment", "annotation", "futureType"] {
    with_items(
      (_, conn) => {
        object_reply(conn, {
          "itemType": kind,
          "DOI": "10.1/sample",
          "extra": 42,
        })
      },
      (items, _) => {
        let item = items.get(@zotctl.ItemKey::parse("ABCD2345"))
        assert_eq(item.item_type, kind)
        assert_true(item.raw is { "data": { "extra": 42, .. }, .. })
        assert_true(
          match kind {
            "book" =>
              item.data is Bibliography({ doi: Some("10.1/sample"), .. })
            "note" => item.data is Note
            "attachment" => item.data is Attachment
            "annotation" => item.data is Annotation
            _ => item.data is Unknown
          },
        )
      },
    )
  }
}

///|
async test "Z037 rejects malformed or misidentified detail responses" {
  let valid = "{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"book\"}}"
  for
    (body, version) in [
      ("[]", "7"),
      ("bad", "7"),
      (valid, "8"),
      (valid, "+7"),
      (valid, ""),
      (valid.replace(old="ABCD2345", new="EFGH5678"), "7"),
      (valid.replace(old="user", new="group"), "7"),
      (valid.replace(old=":0", new=":-1"), "7"),
      (valid.replace(old=":7", new=":7.2"), "7"),
      (valid.replace(old="book", new=" "), "7"),
      (valid.replace(old="\"itemType\"", new="\"version\":8,\"itemType\""), "7"),
      (
        valid.replace(
          old="\"itemType\"",
          new="\"key\":\"EFGH5678\",\"itemType\"",
        ),
        "7",
      ),
      (
        valid.replace(old="\"itemType\"", new="\"creators\":false,\"itemType\""),
        "7",
      ),
      (valid.replace(old="\"itemType\"", new="\"title\":42,\"itemType\""), "7"),
    ] {
    with_items(
      (_, conn) => {
        if version.is_empty() {
          conn.send_response(200, "OK")
        } else {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": version,
          })
        }
        conn.text.write(body)
      },
      (items, _) => {
        let f = expect_failure(() => {
          ignore(items.get(@zotctl.ItemKey::parse("ABCD2345")))
        })
        assert_true(f.reason is InvalidResponse && f.http_status == Some(200))
      },
    )
  }
}

///|
async test "Z037 cached object version yields 304 or refreshed detail" {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  with_items(book, (source, _) => {
    let cache = source.get(key)
    for status in [304, 200] {
      with_items(
        (_, conn) => {
          if status == 304 {
            conn.send_response(304, "Not Modified")
          } else {
            object_reply(conn, { "itemType": "book" }, version=8)
          }
        },
        (target, requests) => {
          let result = target.get_if_modified(key, cache)
          assert_eq(requests.length(), 2)
          assert_eq(
            requests[1].headers.get("If-Modified-Since-Version"),
            Some("7"),
          )
          assert_eq(
            requests[1].headers.get("Zotero-Server-ID"),
            Some("fixture-01"),
          )
          if status == 304 {
            assert_true(result is NotModified)
          } else {
            assert_true(result is Modified({ version: v, .. }) && v.0 == 8L)
          }
        },
      )
    }
  })
}

///|
async test "Z037 never transmit a condition from an unrelated cache" {
  let key = @zotctl.ItemKey::parse("ABCD2345")
  for scenario in ["key", "zero", "instance"] {
    with_items(
      (_, conn) => {
        object_reply(
          conn,
          { "itemType": "book" },
          version=if scenario == "zero" { 0 } else { 7 },
        )
      },
      (source, _) => {
        let cached = source.get(key)
        with_items(
          book,
          (target, requests) => {
            let requested = if scenario == "key" {
              @zotctl.ItemKey::parse("EFGH5678")
            } else {
              key
            }
            let f = expect_failure(() => {
              ignore(target.get_if_modified(requested, cached))
            })
            if scenario == "instance" {
              assert_true(f.reason is InstanceChanged)
              assert_eq(requests.map(r => r.path), ["/api/"])
            } else {
              assert_true(f.reason is InputError)
              assert_true(requests.is_empty())
            }
          },
          id="different",
          root=if scenario == "instance" { 200 } else { 403 },
        )
      },
    )
  }
}

///|
async test "Z037 conditional conflict never serves stale cache" {
  for status in [304, 412] {
    with_items(
      (req, conn) => {
        if req.headers.get("If-Modified-Since-Version") is None {
          book(req, conn)
        } else if status == 304 {
          conn.send_response(304, "Not Modified", extra_headers={
            "Zotero-Server-ID": "different",
          })
        } else {
          conn.send_response(412, "Instance mismatch")
        }
      },
      (items, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let cached = items.get(key)
        let f = expect_failure(() => ignore(items.get_if_modified(key, cached)))
        assert_true(
          f.reason is InstanceChanged && f.http_status == Some(status),
        )
        assert_eq(f.operation, "items.get_if_modified")
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Z037 malformed creator names are not missing names" {
  let creators : Array[Json] = [
    { "creatorType": "author", "firstName": 3, "lastName": "Example" },
    { "creatorType": "author", "lastName": "Example", "name": "Lab" },
    { "creatorType": "", "name": "Lab" },
  ]
  for creator in creators {
    with_items(
      (_, conn) => {
        object_reply(conn, { "itemType": "book", "creators": [creator] })
      },
      (items, _) => {
        let f = expect_failure(() => {
          ignore(items.get(@zotctl.ItemKey::parse("ABCD2345")))
        })
        assert_true(f.reason is InvalidResponse)
      },
    )
  }
}

///|
async test "Z037 matching nested identity in the Zotero book sample" {
  let sample : Json = {
    "key": "ABCD2345",
    "version": 1,
    "library": { "type": "user", "id": 0 },
    "meta": { "creatorSummary": "Example", "numChildren": 1 },
    "data": {
      "key": "ABCD2345",
      "version": 1,
      "itemType": "book",
      "title": "Fixture Alpha",
      "date": "2024",
      "creators": [
        { "creatorType": "author", "firstName": "Alex", "lastName": "Example" },
      ],
      "tags": [{ "tag": "Alpha", "type": 1 }],
      "collections": [],
    },
  }
  with_items(
    (_, conn) => {
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": "1",
      })
      conn.text.write(sample.stringify())
    },
    (items, _) => {
      let item = items.get(@zotctl.ItemKey::parse("ABCD2345"))
      assert_eq(item.version.0, 1L)
      assert_true(item.raw == sample)
      assert_true(
        item.data
        is Bibliography({ title: "Fixture Alpha", date: "2024", doi: None, .. }),
      )
    },
  )
}

///|
async test "Z037 instance mismatch is final even when a 200 body stalls" {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      let root = server.accept()
      defer root.close()
      ignore(root.read_until(b"\r\n\r\n"))
      root.write(
        b"HTTP/1.1 200 OK\r\nX-Zotero-Version: 10.0.11\r\nZotero-API-Version: 3\r\nZotero-Schema-Version: 44\r\nZotero-Server-ID: a\r\nContent-Length: 0\r\n\r\n",
      )
      let conn = server.accept()
      defer conn.close()
      ignore(conn.read_until(b"\r\n\r\n"))
      conn.write(
        b"HTTP/1.1 200 OK\r\nZotero-Server-ID: b\r\nContent-Length: 500\r\n\r\n",
      )
      @async.sleep(3000)
    }
    let items = @zotctl.Client::new(
        base_url="http://\{server.local_addr()}/api/",
        timeout_ms=300,
      )
      .personal_library()
      .items()
    let f = expect_failure(() => {
      ignore(items.get(@zotctl.ItemKey::parse("ABCD2345")))
    })
    assert_true(f.reason is InstanceChanged && f.http_status == Some(200))
  }
}
