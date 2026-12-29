///|
fn check_preview_requests(
  requests : Array[@http.RequestHeader],
  paths : Array[String],
) -> Unit raise {
  assert_eq(requests.map(r => r.path), paths)
  for req in requests {
    assert_true(req.meth is Get)
    for
      name in [
        "Zotero-API-Key", "Authorization", "Cookie", "Zotero-Write-Token", "If-Modified-Since-Version",
        "If-None-Match", "Transfer-Encoding",
      ] {
      assert_true(req.headers.get(name) is None)
    }
    assert_eq(req.headers.get("Content-Length").unwrap_or("0"), "0")
    for _, value in req.headers {
      assert_false(value.contains("DraftMarker"))
    }
    if req.path != "/api/" {
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("fixture-01"))
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
    }
  }
}

///|
async test "preview create standalone always discovers without sending content" {
  with_items(book, (items, requests) => {
    let draft = @zotctl.NewItem::note(Text("DraftMarker &"))
    for _ in 0..<2 {
      let plan = items.preview_create(draft)
      assert_eq(plan.server_id.0, "fixture-01")
      assert_true(plan.library is Personal)
      assert_true(plan.parent is None && plan.parent_version is None)
      assert_eq(plan.after, {
        "itemType": "note",
        "note": "<p>DraftMarker &amp;</p>",
      })
    }
    check_preview_requests(requests, ["/api/", "/api/"])
  })
}

///|
async test "preview create checks only the requested parent each time" {
  let mut version = 0
  let mut missing = false
  with_items(
    (req, conn) => {
      let key = if req.path.has_suffix("ABCD2345") {
        "ABCD2345"
      } else {
        "EFGH2345"
      }
      if missing {
        conn.send_response(404, "Missing")
        return
      }
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": version.to_string(),
      })
      let raw : Json = {
        "key": key,
        "version": version,
        "library": { "type": "user", "id": 77 },
        "data": {
          "itemType": "book",
          "title": "ParentMarker",
          "deleted": false,
        },
      }
      conn.write(@utf8.encode(raw.stringify()))
    },
    (items, requests) => {
      let first = @zotctl.NewItem::note(
        Text("DraftMarker"),
        parent=@zotctl.ItemKey::parse("ABCD2345"),
      )
      let second = @zotctl.NewItem::note(
        Text("DraftMarker"),
        parent=@zotctl.ItemKey::parse("EFGH2345"),
      )
      let paths = []
      let changed = items.preview_create(first)
      assert_true(changed.parent_version is Some(v) && v.0 == 0L)
      guard changed.after is Object(fields) else { fail("missing fields") }
      fields.clear()
      paths.push("/api/")
      paths.push("/api/users/0/items/ABCD2345")
      for (draft, key, v) in [(first, "ABCD2345", 7), (second, "EFGH2345", 9)] {
        version = v
        let plan = items.preview_create(draft)
        assert_eq(plan.server_id.0, "fixture-01")
        assert_true(plan.library is Personal)
        assert_true(plan.parent is Some(k) && k.0 == key)
        assert_true(plan.parent_version is Some(n) && n.0 == v.to_int64())
        assert_eq(plan.after, {
          "itemType": "note",
          "parentItem": key,
          "note": "<p>DraftMarker</p>",
        })
        assert_eq(changed.after, {})
        paths.push("/api/")
        paths.push("/api/users/0/items/" + key)
        check_preview_requests(requests, paths)
      }
      missing = true
      try items.preview_create(second) catch {
        @zotctl.ClientError(f) => {
          assert_true(
            f.reason is NotFound && f.item_key is Some(k) && k.0 == "EFGH2345",
          )
          assert_eq(f.operation, "items.get")
          assert_eq(f.http_status, Some(404))
        }
        e => raise e
      } noraise {
        _ => fail("missing parent accepted")
      }
      check_preview_requests(
        requests,
        paths + ["/api/", "/api/users/0/items/EFGH2345"],
      )
    },
  )
}

///|
async test "preview create rejects unsuitable parents without following links" {
  let cases : Array[(Json, Bool)] = [
    (
      { "itemType": "note", "note": "PrivateMarker", "parentItem": "EFGH2345" },
      false,
    ),
    ({ "itemType": "attachment" }, false),
    ({ "itemType": "annotation" }, false),
    ({ "itemType": "future" }, false),
    ({ "itemType": "book", "deleted": true }, false),
    ({ "itemType": "book", "deleted": 1 }, true),
    ({ "itemType": "book", "parentItem": null }, true),
    ({ "itemType": "book", "parentItem": "EFGH2345" }, true),
  ]
  for (data, malformed) in cases {
    with_items(
      (_, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Last-Modified-Version": "8",
        })
        let raw : Json = {
          "key": "ABCD2345",
          "version": 8,
          "library": { "type": "user", "id": 0 },
          "data": data,
        }
        conn.write(@utf8.encode(raw.stringify()))
      },
      (items, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        try
          items.preview_create(
            @zotctl.NewItem::note(Html("DraftMarker"), parent=key),
          )
        catch {
          @zotctl.ClientError(f) => {
            assert_eq(f.operation, "items.preview_create")
            assert_eq(f.http_status, Some(200))
            assert_true(f.item_key is Some(parent) && parent.0 == key.0)
            assert_true(
              if malformed {
                f.reason is InvalidResponse
              } else {
                f.reason is InputError
              },
            )
            assert_true(f.retry_after_seconds is None)
          }
          e => raise e
        } noraise {
          _ => fail("unsuitable parent accepted")
        }
        check_preview_requests(requests, [
          "/api/", "/api/users/0/items/ABCD2345",
        ])
      },
    )
  }
}

///|
async test "preview create propagates discovery and detail failures" {
  let draft = @zotctl.NewItem::note(
    Text("DraftMarker"),
    parent=@zotctl.ItemKey::parse("ABCD2345"),
  )
  for fault in ["disabled", "identity", "group", "key", "version", "auth"] {
    let root = if fault == "disabled" { 403 } else { 200 }
    with_items(
      (_, conn) => {
        let id = if fault == "identity" { "other" } else { "fixture-01" }
        let status = if fault == "auth" { 401 } else { 200 }
        conn.send_response(status, "Detail", extra_headers={
          "Zotero-Server-ID": id,
          "Last-Modified-Version": "7",
        })
        let raw : Json = {
          "key": if fault == "key" {
            "EFGH2345"
          } else {
            "ABCD2345"
          },
          "version": if fault == "version" {
            8
          } else {
            7
          },
          "library": {
            "type": if fault == "group" {
              "group"
            } else {
              "user"
            },
            "id": 22,
          },
          "data": { "itemType": "book" },
        }
        conn.write(@utf8.encode(raw.stringify()))
      },
      (items, requests) => {
        try items.preview_create(draft) catch {
          @zotctl.ClientError(f) => {
            assert_eq(
              f.operation,
              if root == 403 {
                "server_info"
              } else {
                "items.get"
              },
            )
            assert_eq(
              f.http_status,
              Some(if fault == "auth" { 401 } else { root }),
            )
            assert_true(
              match fault {
                "disabled" => f.reason is ApiDisabled
                "identity" => f.reason is InstanceChanged
                "auth" =>
                  f.reason is AuthRequired &&
                  f.item_key is Some(k) &&
                  k.0 == "ABCD2345"
                _ => f.reason is InvalidResponse
              },
            )
          }
          e => raise e
        } noraise {
          _ => fail("preview succeeded")
        }
        check_preview_requests(
          requests,
          if root == 403 {
            ["/api/"]
          } else {
            ["/api/", "/api/users/0/items/ABCD2345"]
          },
        )
      },
      root~,
    )
  }
}
