///|
async fn import_receipt_reads(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
  saved : Bool,
) -> Unit {
  conn.send_response(200, "Synthetic", extra_headers={
    "Zotero-Server-ID": "writer",
    "Zotero-Schema-Version": "44",
    "Last-Modified-Version": if saved {
      "6"
    } else {
      "5"
    },
    "Total-Results": if saved {
      "1"
    } else {
      "0"
    },
  })
  if req.path == "/api/schema" {
    conn.write(
      b"{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}",
    )
  } else if req.path.has_suffix("&format=versions") {
    conn.write(if saved { b"{\"AAAA2345\":6}" } else { b"{}" })
  } else {
    conn.write(
      if saved {
        b"[{\"key\":\"AAAA2345\",\"version\":6,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"First\"}}]"
      } else {
        b"[]"
      },
    )
  }
}

///|
async test "Conditional import retains an independently confirmed create in a partial physical receipt" {
  create_service(
    conn => {
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Last-Modified-Version": "6",
      })
      conn.write(
        b"{\"successful\":{\"0\":{\"key\":\"AAAA2345\",\"version\":6,\"library\":{\"type\":\"group\",\"id\":7},\"data\":{\"itemType\":\"book\",\"title\":\"First\"}}},\"success\":{\"0\":\"AAAA2345\"},\"failed\":{\"1\":{\"key\":\"\",\"code\":404,\"message\":\"Synthetic private failure text\"}},\"unchanged\":{}}",
      )
    },
    (client, _, tokens, _) => {
      let snapshot = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import(with_schema=true)
      let op = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "First" }),
        @zotctl.NewItem::book({ "title": "Second" }),
      ])
      let result = op.submit(client.authorize_import("Synthetic import"))
      assert_true(
        result is [Created(key, version), Failed(404)] &&
        key.0 == "AAAA2345" &&
        version.0 == 6L,
      )
      assert_eq(tokens.length(), 1)
    },
    write_paths=["/api/groups/7/items"],
    version_condition=Some("5"),
    get=(req, conn) => import_receipt_reads(req, conn, false),
  )
}

///|
async test "Conditional import checks a lost response without attributing the matching row or replaying" {
  let mut saved = false
  create_service(
    conn => {
      saved = true
      conn.send_response(200, "Synthetic truncated response", extra_headers={
        "Zotero-Server-ID": "writer",
        "Content-Length": "999",
      })
      conn.write(b"partial")
      conn.flush_partial_data()
      conn.close()
    },
    (client, _, tokens, _) => {
      let snapshot = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import(with_schema=true)
      let op = snapshot.create_batch([
        @zotctl.NewItem::book({ "title": "First" }),
      ])
      let grant = client.authorize_import("Synthetic import")
      let result = op.submit(grant)
      assert_true(
        result
        is [
          Unknown(
            {
              failure: { reason: Connection, http_status: Some(200), .. },
              candidates: [key],
              checked_complete: true,
              ..
            },
          ),
        ] &&
        key.0 == "AAAA2345",
      )
      let repeated = expect_failure(() => ignore(op.submit(grant)))
      assert_true(repeated.reason is InputError)
      assert_eq(tokens.length(), 1)
    },
    write_paths=["/api/groups/7/items"],
    version_condition=Some("5"),
    get=(req, conn) => import_receipt_reads(req, conn, saved),
  )
}

///|
async test "Partial import recovery keeps the personal account proven by the receipt" {
  let mut dispatched = false
  let recovery : Array[String] = []
  create_service(
    conn => {
      dispatched = true
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Last-Modified-Version": "6",
      })
      conn.write(
        b"{\"successful\":{\"0\":{\"key\":\"AAAA2345\",\"version\":6,\"library\":{\"type\":\"user\",\"id\":17},\"data\":{\"itemType\":\"book\",\"title\":\"First\"}}},\"success\":{\"0\":\"AAAA2345\"},\"failed\":{},\"unchanged\":{}}",
      )
    },
    (client, _, _, _) => {
      let op = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
        .create_batch([
          @zotctl.NewItem::book({ "title": "First" }),
          @zotctl.NewItem::book({ "title": "Second" }),
        ])
      let result = op.submit(client.authorize_import("Synthetic import"))
      assert_true(
        result is [Created(_, _), Unknown({ checked_complete: false, .. })],
      )
      assert_true(recovery is [path] && path.has_prefix("/api/users/17/"))
    },
    write_paths=["/api/users/0/items"],
    version_condition=Some("5"),
    get=(req, conn) => {
      if dispatched {
        recovery.push(req.path)
        conn.send_response(400, "Switched account", extra_headers={
          "Zotero-Server-ID": "writer",
        })
      } else {
        import_receipt_reads(req, conn, false)
      }
    },
  )
}

///|
async test "A lost first personal receipt cannot verify another account's library" {
  let mut dispatched = false
  let mut recovery_reads = 0
  create_service(
    conn => {
      dispatched = true
      conn.send_response(200, "Truncated receipt", extra_headers={
        "Zotero-Server-ID": "writer",
        "Content-Length": "999",
      })
      conn.write(b"partial")
      conn.flush_partial_data()
      conn.close()
    },
    (client, _, tokens, _) => {
      let op = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
        .create_batch([@zotctl.NewItem::book({ "title": "First" })])
      let result = op.submit(client.authorize_import("Synthetic import"))
      assert_true(
        result is [Unknown({ checked_complete: false, candidates: [], .. })],
      )
      assert_eq(recovery_reads, 0)
      assert_eq(tokens.length(), 1)
    },
    write_paths=["/api/users/0/items"],
    version_condition=Some("5"),
    get=(req, conn) => {
      if !dispatched {
        import_receipt_reads(req, conn, false)
      } else {
        recovery_reads += 1
        conn.send_response(200, "Other account", extra_headers={
          "Zotero-Server-ID": "writer",
          "Zotero-Schema-Version": "44",
          "Last-Modified-Version": "6",
          "Total-Results": "1",
        })
        conn.write(
          if req.path.has_suffix("&format=versions") {
            b"{\"AAAA2345\":6}"
          } else {
            b"[{\"key\":\"AAAA2345\",\"version\":6,\"library\":{\"type\":\"user\",\"id\":18},\"data\":{\"itemType\":\"book\",\"title\":\"First\"}}]"
          },
        )
      }
    },
  )
}

///|
async test "Import write 429 hides a numeric grant while keeping shared cooldown active" {
  create_service(
    conn => {
      conn.send_response(429, "Synthetic cooldown", extra_headers={
        "Zotero-Server-ID": "writer",
        "Retry-After": "9876543",
      })
    },
    (client, paths, tokens, _) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .scan_import(with_schema=true)
        .create_batch([@zotctl.NewItem::book({ "title": "First" })])
      let failure = expect_failure(() => {
        ignore(op.submit(client.authorize_import("Synthetic import")))
      })
      assert_eq(failure.http_status, Some(429))
      assert_true(failure.retry_after_seconds is None)
      assert_true(
        op.outcomes() is Some([Rejected({ retry_after_seconds: None, .. })]),
      )
      let before = paths.length()
      let blocked = expect_failure(() => ignore(client.server_info()))
      assert_true(blocked.retry_after_seconds is None)
      assert_eq(paths.length(), before)
      assert_eq(tokens.length(), 1)
    },
    write_paths=["/api/groups/7/items"],
    version_condition=Some("5"),
    key="9876543",
    get=(req, conn) => import_receipt_reads(req, conn, false),
  )
}

///|
async test "Conflicting personal accounts in a receipt do not trigger recovery in an unproven library" {
  let mut dispatched = false
  let mut recovery = 0
  create_service(
    conn => {
      dispatched = true
      conn.send_response(200, "Synthetic", extra_headers={
        "Zotero-Server-ID": "writer",
        "Last-Modified-Version": "7",
      })
      conn.write(
        b"{\"successful\":{\"0\":{\"key\":\"AAAA2345\",\"version\":6,\"library\":{\"type\":\"user\",\"id\":17},\"data\":{\"itemType\":\"book\",\"title\":\"First\"}},\"1\":{\"key\":\"BBBB2345\",\"version\":7,\"library\":{\"type\":\"user\",\"id\":18},\"data\":{\"itemType\":\"book\",\"title\":\"Second\"}}},\"success\":{\"0\":\"AAAA2345\",\"1\":\"BBBB2345\"},\"failed\":{},\"unchanged\":{}}",
      )
    },
    (client, _, _, _) => {
      let op = client
        .personal_library()
        .items()
        .scan_import(with_schema=true)
        .create_batch([
          @zotctl.NewItem::book({ "title": "First" }),
          @zotctl.NewItem::book({ "title": "Second" }),
        ])
      let result = op.submit(client.authorize_import("Synthetic import"))
      assert_true(
        result
        .iter()
        .all(row => row is Unknown({ checked_complete: false, .. })),
      )
      assert_eq(recovery, 0)
    },
    write_paths=["/api/users/0/items"],
    version_condition=Some("5"),
    get=(req, conn) => {
      if dispatched {
        recovery += 1
      }
      import_receipt_reads(req, conn, false)
    },
  )
}
