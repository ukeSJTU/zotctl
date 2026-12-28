///|
async fn with_note_service(
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Library, Array[@http.RequestHeader]) -> Unit,
  root? : async (@http.ServerConnection) -> Unit,
) -> Unit {
  with_note_client(
    respond,
    (client, requests) => run(client.personal_library(), requests),
    root?,
  )
}

///|
async fn with_note_client(
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader]) -> Unit,
  root? : async (@http.ServerConnection) -> Unit,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let requests = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        requests.push(req)
        assert_true(req.meth is Get)
        assert_eq(conn.read_all(), b"")
        if req.path == "/api/" {
          match root {
            Some(respond_root) => respond_root(conn)
            None => note_root(conn)
          }
        } else {
          respond(req, conn)
        }
        conn.end_response()
      })
    }
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api/",
    )
    run(client, requests)
  }
}

///|
async test "obtaining a notes reader is offline" {
  with_note_service((_, _) => fail("unexpected request"), (library, requests) => {
    let notes : @zotctl.Notes = library.notes()
    ignore(notes)
    assert_true(requests.is_empty())
  })
}

///|
async fn note_root(
  conn : @http.ServerConnection,
  id~ : String = "note-fixture",
) -> Unit {
  conn.send_response(200, "Service", extra_headers={
    "X-Zotero-Version": "10.0.11",
    "Zotero-API-Version": "3",
    "Zotero-Schema-Version": "44",
    "Zotero-Server-ID": id,
  })
}

///|
async fn note_detail(
  conn : @http.ServerConnection,
  data : Json,
  key~ : String = "ABCD2345",
  version~ : Int64 = 7L,
  header_version~ : Int64 = version,
  library~ : Json = { "type": "user", "id": 77 },
  instance~ : String? = Some("note-fixture"),
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Last-Modified-Version": header_version.to_string(),
  }
  if instance is Some(id) {
    headers["Zotero-Server-ID"] = id
  }
  conn.send_response(200, "OK", extra_headers=headers)
  let raw : Json = {
    "key": key,
    "version": Json::number(version.to_double(), repr=version.to_string()),
    "library": library,
    "data": data,
  }
  conn.write(@utf8.encode(raw.stringify()))
}

///|
fn check_note_requests(
  requests : Array[@http.RequestHeader],
  paths : Array[String],
  instance~ : String = "note-fixture",
) -> Unit raise {
  assert_eq(requests.map(r => r.path), paths)
  for req in requests {
    assert_true(req.meth is Get)
    for
      name in [
        "Zotero-API-Key", "Authorization", "Cookie", "Zotero-Write-Token", "If-Modified-Since-Version",
        "If-Unmodified-Since-Version", "If-Modified-Since", "If-Unmodified-Since",
        "If-Match", "If-None-Match", "If-Range", "Transfer-Encoding",
      ] {
      assert_true(req.headers.get(name) is None)
    }
    assert_eq(req.headers.get("Content-Length").unwrap_or("0"), "0")
    for name, value in req.headers {
      for marker in ["OldMarker", "DraftMarker", "ResponseMarker"] {
        assert_false(
          name.to_string().contains(marker) ||
          value.contains(marker) ||
          req.path.contains(marker),
        )
      }
    }
    if req.path != "/api/" {
      assert_eq(req.headers.get("Zotero-Server-ID"), Some(instance))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
    } else {
      assert_true(req.headers.get("Zotero-Server-ID") is None)
    }
  }
}

///|
async test "note update previews the exact standalone replacement without writing" {
  with_note_service(
    (_, conn) => {
      note_detail(conn, { "itemType": "note", "note": "OldMarker\r\n&amp;" })
    },
    (library, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let preview : @zotctl.NoteUpdatePreview = library
        .notes()
        .preview_update(key, Text("A & <B>\r\n第二行"))
      assert_eq(preview.server_id.0, "note-fixture")
      assert_true(preview.library is Personal)
      assert_eq(preview.key.0, "ABCD2345")
      assert_true(preview.parent is None)
      assert_eq(preview.version.0, 7L)
      assert_eq(preview.before, "OldMarker\r\n&amp;")
      assert_eq(preview.after, "<p>A &amp; &lt;B&gt;<br>第二行</p>")
      assert_true(preview.changed)
      check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
    },
  )
}

///|
async test "note update rechecks the same child and keeps prior previews intact" {
  let before = "<p>DraftMarker &amp; B</p>\r\n"
  let mut version = 4294967303L
  let mut stored = before
  with_note_service(
    (_, conn) => {
      note_detail(
        conn,
        {
          "itemType": "note",
          "note": stored,
          "parentItem": "EFGH2345",
          "deleted": false,
        },
        version~,
      )
    },
    (library, requests) => {
      let notes = library.notes()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let first = notes.preview_update(key, Html(before))
      assert_eq(first.server_id.0, "note-fixture")
      assert_true(first.library is Personal)
      assert_eq(first.key.0, key.0)
      assert_true(first.parent is Some(k) && k.0 == "EFGH2345")
      assert_eq(first.version.0, 4294967303L)
      assert_eq(first.before, before)
      assert_eq(first.after, before)
      assert_false(first.changed)
      version += 1L
      stored = "<p>DraftMarker &#38; B</p>\r\n"
      let second = notes.preview_update(key, Html(before))
      assert_eq(second.key.0, key.0)
      assert_eq(second.version.0, 4294967304L)
      assert_eq(second.before, stored)
      assert_eq(second.after, before)
      assert_true(second.changed)
      assert_eq(first.version.0, 4294967303L)
      assert_eq(first.before, before)
      assert_eq(first.after, before)
      assert_false(first.changed)
      check_note_requests(requests, [
        "/api/", "/api/users/0/items/ABCD2345", "/api/", "/api/users/0/items/ABCD2345",
      ])
    },
  )
}

///|
fn check_note_failure(
  failure : @zotctl.Failure,
  matches_reason : (@zotctl.Reason) -> Bool,
  operation~ : String = "notes.preview_update",
  status~ : Int32? = Some(200),
  key~ : String? = Some("ABCD2345"),
) -> Unit raise {
  assert_true(matches_reason(failure.reason))
  assert_eq(failure.operation, operation)
  assert_eq(failure.http_status, status)
  assert_eq(failure.item_key.map(k => k.0), key)
  assert_true(failure.retry_after_seconds is None)
  let diagnostic = "\{Repr(failure)}"
  for marker in ["OldMarker", "DraftMarker", "ResponseMarker"] {
    assert_false(diagnostic.contains(marker))
  }
}

///|
async test "note update rejects invalid bodies before discovery" {
  with_note_service((_, _) => fail("invalid input reached service"), (
    library,
    requests,
  ) => {
    let notes = library.notes()
    let key = @zotctl.ItemKey::parse("ABCD2345")
    for text in ["", " \t\r\n\u3000\u00a0", "DraftMarker\u0000tail"] {
      for body in [@zotctl.NoteBody::Text(text), @zotctl.NoteBody::Html(text)] {
        let failure = expect_failure(() => {
          ignore(notes.preview_update(key, body))
        })
        check_note_failure(
          failure,
          reason => reason is InputError,
          status=None,
          key=None,
        )
        check_note_requests(requests, [])
      }
    }
  })
}

///|
async test "note update preserves empty stored HTML and normalizes only text input" {
  with_note_service(
    (_, conn) => note_detail(conn, { "itemType": "note", "note": "" }),
    (library, requests) => {
      let preview = library
        .notes()
        .preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Text(" DraftMarker \"'&amp;\rA\nB \u00a0"),
        )
      assert_eq(preview.before, "")
      assert_eq(
        preview.after,
        "<p> DraftMarker &quot;&#39;&amp;amp;<br>A<br>B \u00a0</p>",
      )
      assert_true(preview.changed)
      check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
    },
  )
}

///|
async test "note update requires a matching detail response instance" {
  let cases : Array[(String?, (@zotctl.Reason) -> Bool)] = [
    (None, reason => reason is InvalidResponse),
    (Some(" \t "), reason => reason is InstanceChanged),
    (Some("different-instance"), reason => reason is InstanceChanged),
  ]
  for (instance, matches_reason) in cases {
    with_note_service(
      (_, conn) => {
        note_detail(
          conn,
          { "itemType": "note", "note": "OldMarker" },
          instance~,
        )
      },
      (library, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let failure = expect_failure(() => {
          ignore(library.notes().preview_update(key, Text("DraftMarker")))
        })
        check_note_failure(
          failure,
          matches_reason,
          operation="items.get",
          key=None,
        )
        check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
        if instance is None {
          let item = library.items().get(key)
          assert_eq(item.key.0, key.0)
          check_note_requests(requests, [
            "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/ABCD2345",
          ])
        }
      },
    )
  }
}

///|
async test "note update rejects other detail types before interpreting note fields" {
  for item_type in ["book", "attachment", "annotation", "unknownType"] {
    with_note_service(
      (_, conn) => {
        note_detail(conn, {
          "itemType": item_type,
          "note": "OldMarker",
          "parentItem": false,
          "deleted": "ResponseMarker",
        })
      },
      (library, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let failure = expect_failure(() => {
          ignore(library.notes().preview_update(key, Text("DraftMarker")))
        })
        check_note_failure(failure, reason => reason is InputError)
        check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
      },
    )
  }
}

///|
async fn check_note_data_failure(
  data : Json,
  matches_reason : (@zotctl.Reason) -> Bool,
  version~ : Int64 = 7L,
) -> Unit {
  with_note_service((_, conn) => note_detail(conn, data, version~), (
    library,
    requests,
  ) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    let failure = expect_failure(() => {
      ignore(library.notes().preview_update(key, Html("<p>DraftMarker</p>")))
    })
    check_note_failure(failure, matches_reason)
    check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
  })
}

///|
async test "note update rejects malformed stored bodies" {
  let cases : Array[Json] = [
    { "itemType": "note", "extra": "ResponseMarker" },
    { "itemType": "note", "note": ["OldMarker"] },
    { "itemType": "note", "note": "OldMarker\u0000tail" },
  ]
  for data in cases {
    check_note_data_failure(data, reason => reason is InvalidResponse)
  }
}

///|
async test "note update rejects malformed and self-referencing parent keys" {
  let parents : Array[Json] = ["", false, null, "bad key", "ABCD2345"]
  for parent in parents {
    check_note_data_failure(
      { "itemType": "note", "note": "OldMarker", "parentItem": parent },
      reason => reason is InvalidResponse,
    )
  }
}

///|
async test "note update requires a boolean deleted flag when present" {
  let flags : Array[Json] = ["ResponseMarker", 1, null]
  for deleted in flags {
    check_note_data_failure(
      { "itemType": "note", "note": "OldMarker", "deleted": deleted },
      reason => reason is InvalidResponse,
      version=0L,
    )
  }
}

///|
async test "note update rejects trashed notes even for identical bodies" {
  check_note_data_failure(
    { "itemType": "note", "note": "<p>DraftMarker</p>", "deleted": true },
    reason => reason is InputError,
  )
}

///|
async test "note update requires a positive version even for identical bodies" {
  check_note_data_failure(
    { "itemType": "note", "note": "<p>DraftMarker</p>" },
    reason => reason is InputError,
    version=0L,
  )
}

///|
async test "note update preserves discovery errors and stops before detail" {
  let mut id = "note-fixture"
  let mut disabled = true
  with_note_service(
    (_, conn) => note_detail(conn, { "itemType": "note", "note": "OldMarker" }),
    (library, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let notes = library.notes()
      let preview : async () -> Unit = () => {
        ignore(notes.preview_update(key, Text("DraftMarker")))
      }
      let failure = expect_failure(preview)
      check_note_failure(
        failure,
        reason => reason is ApiDisabled,
        operation="server_info",
        status=Some(403),
        key=None,
      )
      check_note_requests(requests, ["/api/"])
      disabled = false
      preview()
      id = "changed-instance"
      let failure = expect_failure(preview)
      check_note_failure(
        failure,
        reason => reason is InstanceChanged,
        operation="server_info",
        key=None,
      )
      check_note_requests(requests, [
        "/api/", "/api/", "/api/users/0/items/ABCD2345", "/api/",
      ])
    },
    root=conn => {
      if disabled {
        conn.send_response(403, "Disabled")
      } else {
        note_root(conn, id~)
      }
    },
  )
}

///|
async test "note update preserves detail status errors without treating them as creation" {
  let cases : Array[(Int32, (@zotctl.Reason) -> Bool)] = [
    (404, reason => reason is NotFound),
    (412, reason => reason is InstanceChanged),
  ]
  for (status, matches_reason) in cases {
    with_note_service(
      (_, conn) => {
        conn.send_response(status, "ResponseMarker", extra_headers={
          "Zotero-Server-ID": "note-fixture",
        })
      },
      (library, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let failure = expect_failure(() => {
          ignore(library.notes().preview_update(key, Text("DraftMarker")))
        })
        check_note_failure(
          failure,
          matches_reason,
          operation="items.get",
          status=Some(status),
        )
        check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
      },
    )
  }
}

///|
async test "note update preserves detail decoder identity and version errors" {
  for
    invalid in [
      "wrong key", "cross library", "header version", "nested version",
    ] {
    with_note_service(
      (_, conn) => {
        let fields : Map[String, Json] = {
          "itemType": "note",
          "note": "OldMarker",
          "extra": "ResponseMarker",
        }
        if invalid == "nested version" {
          fields["version"] = 8
        }
        note_detail(
          conn,
          Json::object(fields),
          key=if invalid == "wrong key" { "EFGH2345" } else { "ABCD2345" },
          library=if invalid == "cross library" {
            { "type": "group", "id": 77 }
          } else {
            { "type": "user", "id": 77 }
          },
          header_version=if invalid == "header version" { 8L } else { 7L },
        )
      },
      (library, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let failure = expect_failure(() => {
          ignore(library.notes().preview_update(key, Text("DraftMarker")))
        })
        check_note_failure(
          failure,
          reason => reason is InvalidResponse,
          operation="items.get",
          key=None,
        )
        check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
      },
    )
  }
}

///|
async test "note update retries only the failed GET after zero Retry-After" {
  for retry_path in ["/api/", "/api/users/0/items/ABCD2345"] {
    let mut failed = false
    async fn fail_once(path : String, conn : @http.ServerConnection) -> Bool {
      if failed || retry_path != path {
        return false
      }
      failed = true
      conn.send_response(503, "ResponseMarker", extra_headers={
        "Retry-After": "0",
      })
      true
    }
    with_note_service(
      (req, conn) => {
        if !fail_once(req.path, conn) {
          note_detail(conn, { "itemType": "note", "note": "OldMarker" })
        }
      },
      (library, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let result = library.notes().preview_update(key, Text("DraftMarker"))
        assert_true(result.changed)
        assert_eq(result.before, "OldMarker")
        assert_eq(result.after, "<p>DraftMarker</p>")
        check_note_requests(
          requests,
          if retry_path == "/api/" {
            ["/api/", "/api/", "/api/users/0/items/ABCD2345"]
          } else {
            [
              "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/ABCD2345",
            ]
          },
        )
      },
      root=conn => if !fail_once("/api/", conn) { note_root(conn) },
    )
  }
}

///|
async fn check_raw_note_get(conn : @socket.Tcp, path : String) -> Unit {
  guard conn.read_until(b"\r\n\r\n") is Some(raw) else {
    fail("expected a complete note request header")
  }
  let request = @utf8.decode(raw)
  for marker in ["OldMarker", "DraftMarker", "ResponseMarker"] {
    assert_false(request.contains(marker))
  }
  let lines = request.split("\r\n").to_array()
  assert_eq(lines[0], "GET \{path} HTTP/1.1")
  let instances = []
  let api_versions = []
  for line in lines[1:] {
    guard line.split_once(":") is Some((name, value)) else {
      fail("expected a note request header name and value")
    }
    let name = name.to_owned().to_lower()
    assert_false(name.has_prefix("if-"))
    match name {
      "zotero-api-key"
      | "zotero-write-token"
      | "authorization"
      | "cookie"
      | "transfer-encoding" => fail("unexpected header in note request")
      "content-length" => assert_eq(value.to_owned(), " 0")
      "zotero-server-id" => instances.push(value.to_owned())
      "zotero-api-version" => api_versions.push(value.to_owned())
      _ => ()
    }
  }
  if path == "/api/" {
    assert_true(instances.is_empty())
  } else {
    assert_eq(instances, [" note-fixture"])
    assert_eq(api_versions, [" 3"])
  }
}

///|
async fn raw_note_root(server : @socket.TcpServer) -> Unit {
  let root = server.accept()
  defer root.close()
  check_raw_note_get(root, "/api/")
  root.write(
    b"HTTP/1.1 200 OK\r\nX-Zotero-Version: 10.0.11\r\nZotero-API-Version: 3\r\nZotero-Schema-Version: 44\r\nZotero-Server-ID: note-fixture\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
  )
  assert_eq(root.read_all(), b"")
}

///|
async test "note update rejects missing instance headers before a stalled body or retry" {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let mut detail_attempts = 0
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      raw_note_root(server)
      let detail = server.accept()
      defer detail.close()
      assert_true(
        @utf8.decode(detail.read_until(b"\r\n\r\n").unwrap_or(b"")).has_prefix(
          "GET /api/users/0/items/ABCD2345 HTTP/1.1\r\n",
        ),
      )
      detail_attempts += 1
      detail.write(
        b"HTTP/1.1 200 OK\r\nLast-Modified-Version: 7\r\nContent-Length: 500\r\nConnection: close\r\n\r\n",
      )
      let retry = server.accept()
      defer retry.close()
      ignore(retry.read_until(b"\r\n\r\n"))
      detail_attempts += 1
      let body = b"{\"key\":\"ABCD2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"itemType\":\"note\",\"note\":\"OldMarker\"}}"
      retry.write(
        @utf8.encode(
          "HTTP/1.1 200 OK\r\nZotero-Server-ID: note-fixture\r\nLast-Modified-Version: 7\r\nContent-Length: \{body.length()}\r\nConnection: close\r\n\r\n",
        ),
      )
      retry.write(body)
    }
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api/",
      timeout_ms=300,
    )
    let key = @zotctl.ItemKey::parse("ABCD2345")
    let failure = expect_failure(() => {
      ignore(
        client
        .personal_library()
        .notes()
        .preview_update(key, Text("DraftMarker")),
      )
    })
    check_note_failure(
      failure,
      reason => reason is InvalidResponse,
      operation="items.get",
      key=None,
    )
    assert_eq(detail_attempts, 1)
  }
}

///|
async test "notes.update constructs an offline operation without an outcome" {
  with_note_service(
    (_, conn) => note_detail(conn, { "itemType": "note", "note": "Before" }),
    (library, requests) => {
      let notes = library.notes()
      let preview = notes.preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        Html("After"),
      )
      let operation : @zotctl.NoteUpdateOperation = notes.update(preview)
      assert_true(operation.outcome() is None)
      check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
    },
  )
}
