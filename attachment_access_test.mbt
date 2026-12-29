///|
async fn access_reply(
  conn : @http.ServerConnection,
  body : String,
  version~ : String = "1",
  instance~ : String = "groups-fixture",
  total? : String,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Last-Modified-Version": version,
  }
  if instance != "" {
    headers["Zotero-Server-ID"] = instance
  }
  if total is Some(total) {
    headers["Total-Results"] = total
  }
  conn.send_response(200, "OK", extra_headers=headers)
  conn.text.write(body)
}

///|
fn access_row(
  key : String,
  kind : String,
  library : String,
  parent? : String,
) -> String {
  let link = if parent is Some(p) { ",\"parentItem\":\"\{p}\"" } else { "" }
  "{\"key\":\"\{key}\",\"version\":1,\"library\":\{library},\"data\":{\"itemType\":\"\{kind}\"\{link},\"unknown\":true}}"
}

///|
const ACCESS_USER = "{\"type\":\"user\",\"id\":0}"

///|
const ACCESS_GROUP = "{\"type\":\"group\",\"id\":7}"

///|
async test "Attachments.get preserves the selected attachment and raw data, not notes" {
  for (route, library) in [("users/0", ACCESS_USER), ("groups/7", ACCESS_GROUP)] {
    with_groups(
      (req, conn) => {
        assert_true(req.meth is Get)
        let base = "/api/\{route}/items/"
        let (key, kind) = if req.path == base + "AAAA2345" {
          ("AAAA2345", "attachment")
        } else {
          assert_eq(req.path, base + "BBBB2345")
          ("BBBB2345", "note")
        }
        access_reply(conn, access_row(key, kind, library))
      },
      (client, _) => {
        let selected = if route == "users/0" {
          client.personal_library()
        } else {
          client.group_library(@zotctl.GroupId::parse("7"))
        }
        let attachments = selected.attachments()
        let item = attachments.get(@zotctl.ItemKey::parse("AAAA2345"))
        assert_eq(item.key.0, "AAAA2345")
        assert_eq(item.version.0, 1L)
        assert_true(item.raw is { "data": { "unknown": true, .. }, .. })
        let f = expect_failure(() => {
          ignore(attachments.get(@zotctl.ItemKey::parse("BBBB2345")))
        })
        assert_true(f.reason is InputError)
        assert_eq(f.http_status, Some(200))
      },
    )
  }
}

///|
async test "Attachments.get rejects duplicate instance headers even when joined value equals discovery" {
  let body = access_row("AAAA2345", "attachment", ACCESS_USER)
  with_raw_attachment_service(
    conn => {
      conn.write(
        @utf8.encode(
          "HTTP/1.1 200 OK\r\nZotero-Server-ID: a\r\nZotero-Server-ID: b\r\nLast-Modified-Version: 1\r\nContent-Length: \{body.length()}\r\nConnection: close\r\n\r\n\{body}",
        ),
      )
    },
    (client, requests) => {
      assert_eq(client.server_info().server_id.0, "a,b")
      let f = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .attachments()
          .get(@zotctl.ItemKey::parse("AAAA2345")),
        )
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
      assert_eq(requests, [
        "GET /api/ HTTP/1.1", "GET /api/users/0/items/AAAA2345 HTTP/1.1",
      ])
    },
    instance="a,b",
  )
}

///|
async test "Attachments.list traverses direct children in both libraries and paginates attachments only" {
  for (route, library) in [("users/0", ACCESS_USER), ("groups/7", ACCESS_GROUP)] {
    let base = "/api/\{route}/items/PPPP2345"
    with_groups(
      (req, conn) => {
        assert_true(req.meth is Get)
        check_item_request(req, None)
        if req.path == base {
          access_reply(conn, access_row("PPPP2345", "book", library))
        } else if req.path ==
          base + "/children?start=0&limit=100&sort=dateModified&direction=desc" {
          let note = access_row("NNNN2345", "note", library, parent="PPPP2345")
          let attachment = access_row(
            "AAAA2345",
            "attachment",
            library,
            parent="PPPP2345",
          )
          access_reply(conn, "[\{note},\{attachment}]", total="3", version="9")
        } else {
          assert_eq(
            req.path,
            base + "/children?start=2&limit=1&sort=dateModified&direction=desc",
          )
          let attachment = access_row(
            "BBBB2345",
            "attachment",
            library,
            parent="PPPP2345",
          )
          access_reply(conn, "[\{attachment}]", total="3", version="9")
        }
      },
      (client, requests) => {
        let selected = if route == "users/0" {
          client.personal_library()
        } else {
          client.group_library(@zotctl.GroupId::parse("7"))
        }
        let p = selected
          .attachments()
          .list(@zotctl.ItemKey::parse("PPPP2345"), start=1, limit=1)
        assert_eq(p.entries.map(item => item.key.0), ["BBBB2345"])
        assert_eq(
          (p.start, p.limit, p.total, p.next_start),
          (1, Some(1), 2, None),
        )
        assert_eq(p.version.0, 9L)
        assert_eq(requests.length(), 4)
      },
    )
  }
}

///|
async fn access_scan_failure(
  first : String,
  second : String,
  total~ : String = "2",
  version~ : String = "9",
  instance~ : String = "groups-fixture",
) -> Unit {
  let base = "/api/users/0/items/PPPP2345"
  with_groups(
    (req, conn) => {
      if req.path == base {
        access_reply(conn, access_row("PPPP2345", "book", ACCESS_USER))
      } else if req.path.has_prefix(base + "/children?start=0&") {
        access_reply(conn, first, total="2", version="9")
      } else {
        assert_true(req.path.has_prefix(base + "/children?start=1&"))
        access_reply(conn, second, total~, version~, instance~)
      }
    },
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .attachments()
          .list(@zotctl.ItemKey::parse("PPPP2345"), all=true),
        )
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
      assert_eq(requests.length(), 4)
    },
  )
}

///|
async test "Attachments.list rejects a cross-page key with conflicting types before filtering" {
  let note = access_row("AAAA2345", "note", ACCESS_USER, parent="PPPP2345")
  let attachment = access_row(
    "AAAA2345",
    "attachment",
    ACCESS_USER,
    parent="PPPP2345",
  )
  access_scan_failure("[\{note}]", "[\{attachment}]")
}

///|
async test "Attachments.list rejects a shrinking total even when the new last page is empty" {
  let note = access_row("AAAA2345", "note", ACCESS_USER, parent="PPPP2345")
  access_scan_failure("[\{note}]", "[]", total="1")
}

///|
async test "Attachments.list rejects a changed child collection version" {
  let note = access_row("AAAA2345", "note", ACCESS_USER, parent="PPPP2345")
  let attachment = access_row(
    "BBBB2345",
    "attachment",
    ACCESS_USER,
    parent="PPPP2345",
  )
  access_scan_failure("[\{note}]", "[\{attachment}]", version="10")
}

///|
async test "Attachments.list cannot hide an omitted child behind an identical duplicate" {
  let note = access_row("AAAA2345", "note", ACCESS_USER, parent="PPPP2345")
  access_scan_failure("[\{note}]", "[\{note}]")
}

///|
async test "Attachments.list requires an instance header on the final child page" {
  let note = access_row("AAAA2345", "note", ACCESS_USER, parent="PPPP2345")
  let attachment = access_row(
    "BBBB2345",
    "attachment",
    ACCESS_USER,
    parent="PPPP2345",
  )
  access_scan_failure("[\{note}]", "[\{attachment}]", instance="")
}

///|
async test "Attachments.list rejects a child from a different personal library identity" {
  let base = "/api/users/0/items/PPPP2345"
  with_groups(
    (req, conn) => {
      if req.path == base {
        access_reply(conn, access_row("PPPP2345", "book", ACCESS_USER))
      } else {
        assert_true(req.path.has_prefix(base + "/children?"))
        let row = access_row(
          "AAAA2345",
          "attachment",
          "{\"type\":\"user\",\"id\":7}",
          parent="PPPP2345",
        )
        access_reply(conn, "[\{row}]", total="1")
      }
    },
    (client, _) => {
      let f = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .attachments()
          .list(@zotctl.ItemKey::parse("PPPP2345")),
        )
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
    },
  )
}

///|
async test "Attachments.list distinguishes a validated empty parent from a nonbibliographic parent" {
  for kind in ["book", "note"] {
    with_groups(
      (req, conn) => {
        if req.path == "/api/users/0/items/PPPP2345" {
          access_reply(conn, access_row("PPPP2345", kind, ACCESS_USER))
        } else {
          assert_eq(kind, "book")
          access_reply(conn, "[]", total="0", version="3")
        }
      },
      (client, requests) => {
        let attachments = client.personal_library().attachments()
        let parent = @zotctl.ItemKey::parse("PPPP2345")
        if kind == "book" {
          let p = attachments.list(parent, all=true)
          assert_true(
            p.entries.is_empty() && p.next_start is None && p.total == 0,
          )
          assert_eq(p.version.0, 3L)
          assert_eq(requests.length(), 3)
        } else {
          let f = expect_failure(() => ignore(attachments.list(parent)))
          assert_true(f.reason is InputError)
          assert_eq(f.http_status, Some(200))
          assert_eq(requests.length(), 2)
        }
      },
    )
  }
}

///|
async test "Attachments.get rejects wrong instance, library, key and malformed detail" {
  let correct = access_row("AAAA2345", "attachment", ACCESS_GROUP)
  for
    (row, instance, conflict) in [
      (correct, "other-instance", true),
      (correct, "", false),
      (
        access_row("AAAA2345", "attachment", ACCESS_USER),
        "groups-fixture",
        false,
      ),
      (
        access_row("BBBB2345", "attachment", ACCESS_GROUP),
        "groups-fixture",
        false,
      ),
      (
        access_row("AAAA2345", "attachment", ACCESS_GROUP, parent="AAAA2345"),
        "groups-fixture",
        false,
      ),
      ("{", "groups-fixture", false),
    ] {
    with_groups(
      (req, conn) => {
        assert_eq(req.path, "/api/groups/7/items/AAAA2345")
        access_reply(conn, row, instance~)
      },
      (client, requests) => {
        let group = client.group_library(@zotctl.GroupId::parse("7"))
        let f = expect_failure(() => {
          ignore(group.attachments().get(@zotctl.ItemKey::parse("AAAA2345")))
        })
        assert_true(
          if conflict {
            f.reason is InstanceChanged
          } else {
            f.reason is InvalidResponse
          },
        )
        assert_eq(f.http_status, Some(200))
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Attachments.list stops on child service failure in the selected group" {
  let path = "/api/groups/7/items/PPPP2345"
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      if req.path == path {
        access_reply(conn, access_row("PPPP2345", "book", ACCESS_GROUP))
      } else {
        assert_true(req.path.has_prefix(path + "/children?"))
        conn.send_response(404, "Synthetic server failure", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
        })
        conn.text.write("PATH_SENTINEL")
      }
    },
    (client, requests) => {
      let group = client.group_library(@zotctl.GroupId::parse("7"))
      let f = expect_failure(() => {
        ignore(group.attachments().list(@zotctl.ItemKey::parse("PPPP2345")))
      })
      assert_true(f.reason is HttpError)
      assert_eq(f.http_status, Some(404))
      assert_false("\{Repr(f)}".contains("PATH_SENTINEL"))
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Attachments.get rejects present non-string attachment mode or content type" {
  for field in ["linkMode", "contentType"] {
    let row = access_row("AAAA2345", "attachment", ACCESS_USER).replace(
      old="\"unknown\":true",
      new="\"\{field}\":null",
    )
    with_groups((_, conn) => access_reply(conn, row), (client, requests) => {
      let f = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .attachments()
          .get(@zotctl.ItemKey::parse("AAAA2345")),
        )
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
      assert_eq(requests.length(), 2)
    })
  }
}
