///|
priv struct CatalogFixture {
  requests : Array[String]
  root_headers : Map[@http.CaseInsensitiveString, String]
  headers : Map[@http.CaseInsensitiveString, String]
  mut status : Int32
  mut body : Bytes
}

///|
async fn with_catalog(
  run : async (@zotctl.Client, CatalogFixture) -> Unit,
) -> Unit {
  let fixture : CatalogFixture = {
    requests: [],
    root_headers: {
      "X-Zotero-Version": "10.0.11",
      "Zotero-API-Version": "3",
      "Zotero-Schema-Version": "44",
      "Zotero-Server-ID": "catalog-fixture",
    },
    headers: {
      "Zotero-Schema-Version": "44",
      "Zotero-Server-ID": "catalog-fixture",
    },
    status: 200,
    body: b"[]",
  }
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        fixture.requests.push(req.path)
        assert_true(req.meth is Get)
        for
          name in [
            "Authorization", "Zotero-API-Key", "Cookie", "If-Modified-Since-Version",
          ] {
          assert_true(req.headers.get(name) is None)
        }
        if req.path == "/api/" {
          conn.send_response(200, "Root", extra_headers=fixture.root_headers)
        } else {
          assert_eq(
            req.headers.get("Zotero-Server-ID"),
            Some("catalog-fixture"),
          )
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          let status = fixture.status
          conn.send_response(status, "Catalog", extra_headers=fixture.headers)
          if status == 503 && fixture.headers.get("Retry-After") == Some("0") {
            fixture.status = 200
          }
          if status != 204 && status != 304 {
            conn.write(fixture.body)
          }
        }
        conn.end_response()
      })
    }
    run(
      @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
      fixture,
    )
  }
}

///|
async test "Z003 item types retain source, service order and localized labels" {
  with_catalog((client, s) => {
    let body =
      #|[{"itemType":"futureType","localized":"书籍","unused":true},{"itemType":"book","localized":"书籍"}]
    s.body = @utf8.encode(body)
    let catalog = client.schema_catalog()
    assert_eq(s.requests, [])
    let types = catalog.item_types()
    assert_eq(types.server_id.0, "catalog-fixture")
    assert_eq(types.zotero_schema_version, 44)
    assert_eq(
      types.entries.map((e : @zotctl.SchemaCatalogEntry) => {
        (e.name, e.localized)
      }),
      [("futureType", "书籍"), ("book", "书籍")],
    )
    assert_eq(s.requests, ["/api/", "/api/itemTypes"])
  })
}

///|
async test "Z004 item fields use field names and allow an empty directory" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    assert_true(catalog.item_fields().entries.is_empty())
    let body =
      #|[{"field":"futureField","localized":"Édition"}]
    s.body = @utf8.encode(body)
    let fields = catalog.item_fields()
    assert_eq(fields.entries[0].name, "futureField")
    assert_eq(fields.entries[0].localized, "Édition")
    assert_eq(s.requests, [
      "/api/", "/api/itemFields", "/api/", "/api/itemFields",
    ])
  })
}

///|
async test "Z005 fields for a type send the UTF-8 value as one query parameter" {
  with_catalog((client, s) => {
    let body =
      #|[{"field":"title","localized":"标题"}]
    s.body = @utf8.encode(body)
    let fields = client.schema_catalog().fields_for_type("未来&locale=x+#?%/")
    assert_eq(fields.entries[0].name, "title")
    assert_eq(fields.entries[0].localized, "标题")
    assert_eq(s.requests, [
      "/api/", "/api/itemTypeFields?itemType=%E6%9C%AA%E6%9D%A5%26locale%3Dx%2B%23%3F%25%2F",
    ])
  })
}

///|
async test "Z006 creator roles are scoped to an item type and keep order" {
  with_catalog((client, s) => {
    let body =
      #|[{"creatorType":"author","localized":"作者"},{"creatorType":"futureRole","localized":"编辑"}]
    s.body = @utf8.encode(body)
    let roles = client.schema_catalog().creator_types_for_type("book")
    assert_eq(roles.entries.map(e => (e.name, e.localized)), [
      ("author", "作者"),
      ("futureRole", "编辑"),
    ])
    assert_eq(s.requests, ["/api/", "/api/itemTypeCreatorTypes?itemType=book"])
  })
}

///|
async test "Z007 creator name fields retain the upstream English labels" {
  with_catalog((client, s) => {
    let body =
      #|[{"field":"firstName","localized":"First"},{"field":"lastName","localized":"Last"},{"field":"name","localized":"Name"}]
    s.body = @utf8.encode(body)
    let fields = client.schema_catalog().creator_fields()
    assert_eq(
      fields.entries.map((e : @zotctl.SchemaCatalogEntry) => {
        (e.name, e.localized)
      }),
      [("firstName", "First"), ("lastName", "Last"), ("name", "Name")],
    )
    assert_eq(s.requests, ["/api/", "/api/creatorFields"])
  })
}

///|
async fn expect_catalog_error(
  query : async () -> @zotctl.SchemaCatalogResult,
  reason_matches : (@zotctl.Reason) -> Bool,
  status : Int32?,
) -> Unit {
  try query() catch {
    @zotctl.ClientError(f) => {
      assert_true(
        reason_matches(f.reason),
        msg="expected status \{Repr(status)}: \{Repr(f)}",
      )
      assert_eq(f.http_status, status)
    }
    e => raise e
  } noraise {
    _ => fail("expected catalog error")
  }
}

///|
async test "catalog type filters reject empty, whitespace and control input before discovery" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    for
      value in [
        "", " ", "book chapter", "book\u{00A0}", "book\n", "x\u{007F}", "x\u{0080}",
        "x\u{202E}",
      ] {
      expect_catalog_error(
        () => catalog.fields_for_type(value),
        reason => reason is InputError,
        None,
      )
      expect_catalog_error(
        () => catalog.creator_types_for_type(value),
        reason => reason is InputError,
        None,
      )
    }
    assert_eq(s.requests, [])
  })
}

///|
async test "catalog preserves Zotero's HTTP 400 as a type input error" {
  with_catalog((client, s) => {
    s.status = 400
    s.body = b"SENSITIVE"
    let catalog = client.schema_catalog()
    expect_catalog_error(
      () => catalog.fields_for_type("notKnown"),
      reason => reason is InputError,
      Some(400),
    )
    expect_catalog_error(
      () => catalog.creator_types_for_type("notKnown"),
      reason => reason is InputError,
      Some(400),
    )
    assert_eq(s.requests, [
      "/api/", "/api/itemTypeFields?itemType=notKnown", "/api/", "/api/itemTypeCreatorTypes?itemType=notKnown",
    ])
  })
}

///|
async test "catalog trusts only a unique valid identity on a non-success reply" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    s.status = 400
    for value in ["", "catalog-fixture,catalog-fixture"] {
      s.headers["Zotero-Server-ID"] = value
      expect_catalog_error(
        () => catalog.fields_for_type("futureType"),
        reason => reason is InputError,
        Some(400),
      )
    }
    s.headers["Zotero-Server-ID"] = "replacement"
    expect_catalog_error(
      () => catalog.fields_for_type("futureType"),
      reason => reason is InstanceChanged,
      Some(400),
    )
    s.requests.clear()
    s.status = 503
    s.headers["Retry-After"] = "60"
    s.headers["Zotero-Server-ID"] = "replacement"
    expect_catalog_error(
      () => catalog.fields_for_type("futureType"),
      reason => reason is InstanceChanged,
      Some(503),
    )
    assert_eq(s.requests, ["/api/", "/api/itemTypeFields?itemType=futureType"])
    s.headers["Zotero-Server-ID"] = "catalog-fixture,catalog-fixture"
    expect_catalog_error(
      () => catalog.fields_for_type("futureType"),
      reason => reason is HttpError,
      Some(503),
    )
  })
}

///|
async test "catalog rejects missing, ambiguous and drifting schema version headers" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    s.headers.remove("Zotero-Schema-Version")
    expect_catalog_error(
      () => catalog.item_types(),
      reason => reason is InvalidResponse,
      Some(200),
    )
    for value in ["", "44,44", "45"] {
      s.headers["Zotero-Schema-Version"] = value
      expect_catalog_error(
        () => catalog.item_types(),
        reason => reason is InvalidResponse,
        Some(200),
      )
    }
    s.headers["Zotero-Schema-Version"] = "44"
    assert_eq(catalog.item_types().zotero_schema_version, 44)
  })
}

///|
async test "catalog rejects missing and ambiguous identities but reports a valid replacement" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    s.headers.remove("Zotero-Server-ID")
    expect_catalog_error(
      () => catalog.item_types(),
      reason => reason is InvalidResponse,
      Some(200),
    )
    for value in ["", "catalog-fixture,catalog-fixture", "catalog-fixture,"] {
      s.headers["Zotero-Server-ID"] = value
      expect_catalog_error(
        () => catalog.item_types(),
        reason => reason is InvalidResponse,
        Some(200),
      )
    }
    s.headers["Zotero-Server-ID"] = "replacement"
    expect_catalog_error(
      () => catalog.item_types(),
      reason => reason is InstanceChanged,
      Some(200),
    )
  })
}

///|
async fn with_raw_catalog(
  run : async (@zotctl.SchemaCatalog, Array[String], Ref[String], Ref[String]) -> Unit,
) -> Unit {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let requests : Array[String] = []
  let root_identity = Ref(catalog_identity_header)
  let directory_headers = Ref(catalog_identity_header + catalog_version_header)
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      for ;; {
        let conn = server.accept()
        defer conn.close()
        let raw = @utf8.decode(conn.read_until(b"\r\n\r\n").unwrap())
        let line = raw.split("\r\n").next().unwrap().to_owned()
        requests.push(line)
        let root = line == "GET /api/ HTTP/1.1"
        let headers = if root {
          "X-Zotero-Version: 10.0.11\r\nZotero-API-Version: 3\r\n" +
          root_identity.val +
          catalog_version_header
        } else {
          directory_headers.val
        }
        let body = if root { "" } else { "[]" }
        conn.write(
          @utf8.encode(
            "HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: \{body.length()}\r\n\{headers}\r\n\{body}",
          ),
        )
      }
    }
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api/",
    )
    run(client.schema_catalog(), requests, root_identity, directory_headers)
  }
}

///|
let catalog_identity_header = "Zotero-Server-ID: catalog-fixture\r\n"

///|
let catalog_version_header = "Zotero-Schema-Version: 44\r\n"

///|
async test "catalog never binds a malformed root identity and recovers on the same client" {
  with_raw_catalog((catalog, requests, root_identity, _) => {
    let root = "GET /api/ HTTP/1.1"
    for
      header in [
        "",
        "Zotero-Server-ID: \t \r\n",
        catalog_identity_header + "zotero-server-id: catalog-fixture\r\n",
        "Zotero-Server-ID: invalid\u{0000}id\r\n",
      ] {
      root_identity.val = header
      requests.clear()
      expect_catalog_error(
        () => catalog.item_types(),
        reason => reason is InvalidResponse,
        Some(200),
      )
      assert_eq(requests, [root])
    }
    root_identity.val = catalog_identity_header
    requests.clear()
    assert_eq(catalog.item_types().server_id.0, "catalog-fixture")
    assert_eq(requests, [root, "GET /api/itemTypes HTTP/1.1"])
    root_identity.val = "Zotero-Server-ID: replacement\r\n"
    requests.clear()
    expect_catalog_error(
      () => catalog.item_types(),
      reason => reason is InstanceChanged,
      Some(200),
    )
    assert_eq(requests, [root])
  })
}

///|
async test "catalog rejects repeated directory identity and version headers on the wire" {
  with_raw_catalog((catalog, requests, _, headers) => {
    for
      duplicate in [
        "zotero-server-id: catalog-fixture\r\n", "zotero-schema-version: 44\r\n",
      ] {
      headers.val = catalog_identity_header + catalog_version_header + duplicate
      requests.clear()
      expect_catalog_error(
        () => catalog.item_types(),
        reason => reason is InvalidResponse,
        Some(200),
      )
      assert_eq(requests, ["GET /api/ HTTP/1.1", "GET /api/itemTypes HTTP/1.1"])
    }
  })
}

///|
async test "catalog validates the successful version header before reporting an instance replacement" {
  with_raw_catalog((catalog, requests, _, headers) => {
    let replacement = "Zotero-Server-ID: replacement\r\n"
    for
      version in [
        "",
        "Zotero-Schema-Version: 45\r\n",
        catalog_version_header + "zotero-schema-version: 44\r\n",
      ] {
      headers.val = replacement + version
      requests.clear()
      expect_catalog_error(
        () => catalog.item_types(),
        reason => reason is InvalidResponse,
        Some(200),
      )
      assert_eq(requests, ["GET /api/ HTTP/1.1", "GET /api/itemTypes HTTP/1.1"])
    }
    headers.val = replacement + catalog_version_header
    expect_catalog_error(
      () => catalog.item_types(),
      reason => reason is InstanceChanged,
      Some(200),
    )
  })
}

///|
async test "catalog rejects duplicate JSON keys even in ignored properties" {
  with_catalog((client, s) => {
    let body =
      #|[{"itemType":"book","localized":"书籍","extra":{"a":1,"a":2}}]
    s.body = @utf8.encode(body)
    expect_catalog_error(
      () => client.schema_catalog().item_types(),
      reason => reason is InvalidResponse,
      Some(200),
    )
  })
}

///|
async test "catalog rejects duplicate protocol names without discarding a row" {
  with_catalog((client, s) => {
    let body =
      #|[{"itemType":"book","localized":"书籍"},{"itemType":"book","localized":"Book"}]
    s.body = @utf8.encode(body)
    expect_catalog_error(
      () => client.schema_catalog().item_types(),
      reason => reason is InvalidResponse,
      Some(200),
    )
  })
}

///|
async test "catalog rejects blank names or labels and unsafe display characters in either" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    for
      value in [
        "", " \u{3000}", "x\u{0000}", "x\t", "x\n", "x\u{001F}", "x\u{007F}", "x\u{009F}",
        "x\u{2028}", "x\u{2029}", "x\u{061C}", "x\u{200E}", "x\u{200F}", "x\u{202A}",
        "x\u{202E}", "x\u{2066}", "x\u{2069}",
      ] {
      for (name, label) in [(value, "Book"), ("book", value)] {
        let body : Json = [{ "itemType": name, "localized": label }]
        s.body = @utf8.encode(body.stringify())
        expect_catalog_error(
          () => catalog.item_types(),
          reason => reason is InvalidResponse,
          Some(200),
        )
      }
    }
  })
}

///|
async test "catalog rejects malformed UTF-8 and rows with the wrong shape" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    for
      body in [
        b"[{\"itemType\":\"book\",\"localized\":\"\xff\"}]", b"[", b"{}", b"[null]",
        b"[{\"field\":\"book\",\"localized\":\"Book\"}]", b"[{\"itemType\":\"book\"}]",
        b"[{\"itemType\":\"book\",\"localized\":5}]",
      ] {
      s.body = body
      expect_catalog_error(
        () => catalog.item_types(),
        reason => reason is InvalidResponse,
        Some(200),
      )
    }
  })
}

///|
async test "catalog refreshes localized labels at the same instance and schema version" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    let first =
      #|[{"itemType":"book","localized":"Book"}]
    let second =
      #|[{"itemType":"book","localized":"书籍"}]
    s.body = @utf8.encode(first)
    let old = catalog.item_types()
    s.body = @utf8.encode(second)
    let updated = catalog.item_types()
    assert_eq(old.zotero_schema_version, updated.zotero_schema_version)
    assert_eq(old.entries[0].localized, "Book")
    assert_eq(updated.entries[0].localized, "书籍")
    assert_eq(s.requests, ["/api/", "/api/itemTypes", "/api/", "/api/itemTypes"])
  })
}

///|
async test "catalog preserves schema HTTP diagnostics and only accepts 200 for a directory" {
  with_catalog((client, s) => {
    let catalog = client.schema_catalog()
    s.headers.remove("Zotero-Server-ID")
    for
      (status, reason) in [
        (401, (r : @zotctl.Reason) => r is AuthRequired),
        (412, r => r is InstanceChanged),
        (501, r => r is UnsupportedVersion),
        (204, r => r is InvalidResponse),
        (304, r => r is InvalidResponse),
        (500, r => r is HttpError),
      ] {
      s.status = status
      expect_catalog_error(() => catalog.item_types(), reason, Some(status))
    }
  })
}

///|
async test "catalog retries a transient GET without refetching discovery or the snapshot" {
  with_catalog((client, s) => {
    s.status = 503
    s.headers["Retry-After"] = "0"
    assert_true(client.schema_catalog().item_types().entries.is_empty())
    assert_eq(s.requests, ["/api/", "/api/itemTypes", "/api/itemTypes"])
  })
}

///|
async test "catalog records Retry-After and applies the cooldown to the next discovery" {
  with_catalog((client, s) => {
    s.status = 503
    s.headers["Retry-After"] = "60"
    let catalog = client.schema_catalog()
    for status in [Some(503), None] {
      try catalog.item_types() catch {
        @zotctl.ClientError(f) => {
          assert_true(f.reason is HttpError)
          assert_eq(f.http_status, status)
          assert_true(
            f.retry_after_seconds is Some(delay) && delay > 30N && delay <= 60N,
          )
        }
        e => raise e
      } noraise {
        _ => fail("expected catalog cooldown")
      }
    }
    assert_eq(s.requests, ["/api/", "/api/itemTypes"])
  })
}
