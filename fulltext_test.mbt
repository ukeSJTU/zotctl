///|
async test "Z107 Z108 Fulltext::changes binds an initial exact version map to each library" {
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      let body = match req.path {
        "/api/users/0/fulltext?since=0" => "{\"ABCD2345\":0}"
        "/api/groups/7/fulltext?since=9007199254740991" =>
          "{\"ABCD2345\":9223372036854775807}"
        "/api/groups/7/fulltext?since=4" => "{}"
        _ => fail("unexpected fulltext changes route")
      }
      conn.send_response(200, "Fixture", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
      })
      if !body.is_empty() {
        conn.text.write(body)
      }
    },
    (client, requests) => {
      let personal = client.personal_library().fulltext().changes(0)
      let group = client.group_library(@zotctl.GroupId::parse("7")).fulltext()
      let changed = group.changes(9007199254740991L)
      assert_true(personal.library is Personal)
      assert_true(changed.library is Group(id) && id.0 == 7L)
      assert_eq(personal.server_id.0, "groups-fixture")
      assert_eq(changed.server_id.0, "groups-fixture")
      assert_eq(personal.versions["ABCD2345"].0, 0L)
      assert_eq(changed.versions["ABCD2345"].0, 9223372036854775807L)
      assert_true(group.changes(4).versions.is_empty())
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/fulltext?since=0", "/api/groups/7/fulltext?since=9007199254740991",
        "/api/groups/7/fulltext?since=4",
      ])
    },
  )
}

///|
async test "Z107 Fulltext::changes rejects unsafe since before discovery" {
  with_groups((_, _) => fail("unexpected fulltext request"), (client, requests) => {
    for since in [-1L, 9007199254740992L] {
      let failure = expect_failure(() => {
        ignore(client.personal_library().fulltext().changes(since))
      })
      assert_true(failure.reason is InputError)
      assert_true(failure.http_status is None)
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z107 Fulltext::changes rejects the whole invalid version map" {
  for
    body in [
      "{\"ABCD2345\":5,\"NOTAKEY!\":6}", "{\"ABCD2345\":4}", "{\"ABCD2345\":3}",
      "{\"ABCD2345\":-1}", "{\"ABCD2345\":5.0}", "{\"ABCD2345\":5e0}", "{\"ABCD2345\":9223372036854775808}",
      "{\"ABCD2345\":\"5\"}", "{\"ABCD2345\":null}", "[]", "{\"ABCD2345\":5,\"ABCD2345\":6}",
    ] {
    with_groups(
      (_, conn) => {
        conn.send_response(200, "Fixture", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
        })
        if !body.is_empty() {
          conn.text.write(body)
        }
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(client.personal_library().fulltext().changes(4))
        })
        assert_true(f.reason is InvalidResponse, msg=body)
        assert_eq(f.http_status, Some(200))
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/fulltext?since=4",
        ])
      },
    )
  }
}

///|
async test "Z107 Fulltext::changes requires unique discovery and success identity" {
  for instance in ["", "groups-fixture,groups-fixture"] {
    with_groups(
      (_, _) => fail("unexpected resource request"),
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(client.personal_library().fulltext().changes(0))
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(200))
        assert_eq(requests.map(req => req.path), ["/api/"])
      },
      instance~,
    )
  }
  for
    identity in [
      None,
      Some(""),
      Some("groups-fixture,groups-fixture"),
      Some("other"),
    ] {
    with_groups(
      (_, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        if identity is Some(id) {
          headers["Zotero-Server-ID"] = id
        }
        conn.send_response(200, "Fixture", extra_headers=headers)
        conn.text.write("{}")
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(client.personal_library().fulltext().changes(0))
        })
        if identity == Some("other") {
          assert_true(f.reason is InstanceChanged)
        } else {
          assert_true(
            f.reason is InvalidResponse,
            msg=Repr(identity).to_string(),
          )
        }
        assert_eq(f.http_status, Some(200))
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/fulltext?since=0",
        ])
      },
    )
  }
}

///|
fn fulltext_attachment_detail(
  kind~ : String = "user",
  id~ : String = "0",
  item_type~ : String = "attachment",
  metadata~ : String = ",\"linkMode\":\"imported_file\",\"contentType\":\"application/pdf\"",
) -> String {
  let row =
    $|{"key":"ABCD2345","version":41,"library":{"type":"\{kind}","id":\{id}},"data":{"itemType":"\{item_type}"\{metadata}}}
  row
}

///|
async fn fulltext_response(
  conn : @http.ServerConnection,
  body : String,
  status~ : Int32 = 200,
  identity~ : String? = Some("groups-fixture"),
  version~ : String? = None,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = Map([])
  if identity is Some(id) {
    headers["Zotero-Server-ID"] = id
  }
  if version is Some(v) {
    headers["Last-Modified-Version"] = v
  }
  conn.send_response(status, "Fixture", extra_headers=headers)
  if !body.is_empty() {
    conn.text.write(body)
  }
}

///|
async test "Z103 Z104 Z108 Fulltext::get follows changes with strict same-key group detail and independent versions" {
  with_groups(
    (req, conn) => {
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      match req.path {
        "/api/users/0/items/ABCD2345" =>
          fulltext_response(
            conn,
            fulltext_attachment_detail(),
            version=Some("41"),
          )
        "/api/users/0/items/ABCD2345/fulltext" =>
          fulltext_response(conn, "{\"content\":\"\"}", version=Some("0"))
        "/api/groups/7/fulltext?since=0" =>
          fulltext_response(conn, "{\"ABCD2345\":9007199254740997}")
        "/api/groups/7/items/ABCD2345" =>
          fulltext_response(
            conn,
            fulltext_attachment_detail(kind="group", id="7"),
            version=Some("41"),
          )
        "/api/groups/7/items/ABCD2345/fulltext" =>
          fulltext_response(
            conn,
            "{\"content\":\"索引😀é\",\"indexedPages\":2,\"totalPages\":5,\"indexedChars\":9007199254740999,\"totalChars\":9223372036854775807,\"future\":{}}",
            version=Some("9007199254740997"),
          )
        _ => fail("unexpected detail or fulltext route")
      }
    },
    (client, requests) => {
      let group = client.group_library(@zotctl.GroupId::parse("7")).fulltext()
      let changes = group.changes(0)
      let key = @zotctl.ItemKey::parse(changes.versions.keys().next().unwrap())
      guard group.get(key) is Read(text) else {
        fail("expected indexed group text")
      }
      assert_eq(text.server_id.0, "groups-fixture")
      assert_true(text.library is Group(id) && id.0 == 7L)
      assert_eq(text.key.0, key.0)
      assert_eq(text.object_version.0, 41L)
      assert_eq(text.fulltext_version.0, changes.versions[key.0].0)
      assert_eq(text.content, "索引😀é")
      assert_eq(text.indexed_pages, Some(2L))
      assert_eq(text.total_pages, Some(5L))
      assert_eq(text.indexed_chars, Some(9007199254740999L))
      assert_eq(text.total_chars, Some(9223372036854775807L))
      guard client.personal_library().fulltext().get(key) is Read(empty) else {
        fail("expected empty indexed text")
      }
      assert_true(empty.library is Personal)
      assert_eq(empty.content, "")
      assert_eq(empty.fulltext_version.0, 0L)
      assert_true(
        empty.indexed_pages is None &&
        empty.total_pages is None &&
        empty.indexed_chars is None &&
        empty.total_chars is None,
      )
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/groups/7/fulltext?since=0", "/api/groups/7/items/ABCD2345",
        "/api/groups/7/items/ABCD2345/fulltext", "/api/users/0/items/ABCD2345", "/api/users/0/items/ABCD2345/fulltext",
      ])
    },
  )
}

///|
async test "Z103 Fulltext::get slices by Unicode scalars with progress-only continuation" {
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/items/ABCD2345" =>
          fulltext_response(
            conn,
            fulltext_attachment_detail(),
            version=Some("41"),
          )
        "/api/users/0/items/ABCD2345/fulltext" =>
          fulltext_response(
            conn,
            "{\"content\":\"索引😀é\",\"indexedChars\":3}",
            version=Some("7"),
          )
        _ => fail("unexpected range route")
      }
    },
    (client, requests) => {
      let fulltext = client.personal_library().fulltext()
      let key = @zotctl.ItemKey::parse("ABCD2345")
      for
        (offset, length, expected, count, next) in [
          (None, None, "索引😀é", 5, None),
          (Some(2), Some(2), "😀e", 2, Some(4)),
          (Some(4), None, "́", 1, None),
          (Some(1), Some(2147483647), "引😀é", 4, None),
          (Some(20), Some(2147483647), "", 0, None),
          (Some(2), Some(0), "", 0, None),
        ] {
        guard fulltext.get(key, offset?, length?) is Read(text) else {
          fail("expected indexed text")
        }
        assert_eq(text.content, expected)
        assert_eq(text.offset, offset.unwrap_or(0))
        assert_eq(text.length, count)
        assert_eq(text.total_scalars, 5)
        assert_eq(text.next_offset, next)
        assert_eq(text.indexed_chars, Some(3L))
      }
      assert_eq(requests.length(), 13)
    },
  )
}

///|
async test "Z103 Fulltext::get rejects negative bounds locally" {
  with_groups((_, _) => fail("unexpected fulltext request"), (client, requests) => {
    let fulltext = client.personal_library().fulltext()
    let key = @zotctl.ItemKey::parse("ABCD2345")
    for (offset, length) in [(-1, 1), (0, -1)] {
      let f = expect_failure(() => ignore(fulltext.get(key, offset~, length~)))
      assert_true(f.reason is InputError)
      assert_true(f.http_status is None)
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z103 Fulltext::get checks detail 404 identity before accepting NotFound" {
  for
    identity in [
      None,
      Some(""),
      Some("groups-fixture,groups-fixture"),
      Some("other"),
      Some("groups-fixture"),
    ] {
    with_groups(
      (req, conn) => {
        assert_eq(req.path, "/api/users/0/items/ABCD2345")
        fulltext_response(conn, "private-marker", status=404, identity~)
      },
      (client, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let f = expect_failure(() => {
          ignore(client.personal_library().fulltext().get(key))
        })
        match identity {
          Some("other") => assert_true(f.reason is InstanceChanged)
          Some("groups-fixture") => assert_true(f.reason is NotFound)
          _ => assert_true(f.reason is InvalidResponse)
        }
        assert_eq(f.http_status, Some(404))
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/items/ABCD2345",
        ])
      },
    )
  }
}

///|
async test "Z103 Fulltext::get rejects unproven fulltext 404 identity before classification" {
  for
    identity in [
      None,
      Some(""),
      Some("groups-fixture,groups-fixture"),
      Some("other"),
    ] {
    with_groups(
      (req, conn) => {
        match req.path {
          "/api/users/0/items/ABCD2345" =>
            fulltext_response(
              conn,
              fulltext_attachment_detail(),
              version=Some("41"),
            )
          "/api/users/0/items/ABCD2345/fulltext" =>
            fulltext_response(conn, "private-marker", status=404, identity~)
          _ => fail("unexpected resource request")
        }
      },
      (client, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let f = expect_failure(() => {
          ignore(client.personal_library().fulltext().get(key))
        })
        if identity is Some("other") {
          assert_true(f.reason is InstanceChanged)
        } else {
          assert_true(f.reason is InvalidResponse)
        }
        assert_eq(f.http_status, Some(404))
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items/ABCD2345/fulltext",
        ])
      },
    )
  }
}

///|
async test "Z104 Fulltext::get classifies only confirmed cache 404 from prior attachment evidence" {
  let cases : Array[(String, String)] = [
    (
      ",\"linkMode\":\"imported_file\",\"contentType\":\"application/pdf\"", "CACHE_MISS",
    ),
    (
      ",\"linkMode\":\"imported_url\",\"contentType\":\"text/html\"", "CACHE_MISS",
    ),
    (
      ",\"linkMode\":\"linked_file\",\"contentType\":\"application/epub+zip\"", "CACHE_MISS",
    ),
    (",\"linkMode\":\"linked_url\"", "NOT_APPLICABLE"),
    (
      ",\"linkMode\":\"linked_file\",\"contentType\":\"image/png\"", "NOT_APPLICABLE",
    ),
    (
      ",\"linkMode\":\"future\",\"contentType\":\"application/pdf\"", "UNAVAILABLE",
    ),
    (",\"contentType\":\"application/pdf\"", "UNAVAILABLE"),
    (",\"linkMode\":\"linked_file\",\"contentType\":\" \"", "UNAVAILABLE"),
    (
      ",\"linkMode\":\"linked_file\",\"contentType\":\"not-a-mime\"", "UNAVAILABLE",
    ),
    (",\"linkMode\":\"linked_file\",\"contentType\":\"image/\"", "UNAVAILABLE"),
    (",\"linkMode\":\"linked_file\",\"contentType\":\"/png\"", "UNAVAILABLE"),
    (",\"linkMode\":\"linked_file\",\"contentType\":\"image/*\"", "UNAVAILABLE"),
    (
      ",\"linkMode\":\"linked_file\",\"contentType\":\"image/ png\"", "UNAVAILABLE",
    ),
    (
      ",\"linkMode\":\"linked_file\",\"contentType\":\"image/png/extra\"", "UNAVAILABLE",
    ),
    (
      ",\"linkMode\":\"linked_file\",\"contentType\":\"application/vnd.example+json\"",
      "NOT_APPLICABLE",
    ),
    (",\"linkMode\":\"imported_file\"", "UNAVAILABLE"),
  ]
  for (metadata, expected) in cases {
    with_groups(
      (req, conn) => {
        match req.path {
          "/api/groups/7/items/ABCD2345" =>
            fulltext_response(
              conn,
              fulltext_attachment_detail(kind="group", id="7", metadata~),
              version=Some("41"),
            )
          "/api/groups/7/items/ABCD2345/fulltext" =>
            fulltext_response(conn, "private-marker", status=404)
          _ => fail("unexpected resource request")
        }
      },
      (client, requests) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let result = client
          .group_library(@zotctl.GroupId::parse("7"))
          .fulltext()
          .get(key)
        guard result is Unavailable(missing) else {
          fail("expected unavailable cache")
        }
        let code = match missing.reason {
          CacheMiss => "CACHE_MISS"
          NotApplicable => "NOT_APPLICABLE"
          Unavailable => "UNAVAILABLE"
        }
        assert_eq(code, expected, msg=metadata)
        assert_eq(missing.http_status, 404)
        assert_eq(missing.server_id.0, "groups-fixture")
        assert_true(missing.library is Group(id) && id.0 == 7L)
        assert_eq(missing.key.0, key.0)
        assert_eq(missing.object_version.0, 41L)
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/groups/7/items/ABCD2345", "/api/groups/7/items/ABCD2345/fulltext",
        ])
      },
    )
  }
}

///|
async test "Z103 Fulltext::get rejects malformed successful responses without returning content" {
  for
    (body, version) in [
      ("{}", Some("1")),
      ("[]", Some("1")),
      ("{\"content\":1}", Some("1")),
      ("{\"content\":\"BODY_SENTINEL\",\"indexedPages\":null}", Some("1")),
      ("{\"content\":\"BODY_SENTINEL\",\"totalPages\":-1}", Some("1")),
      ("{\"content\":\"BODY_SENTINEL\",\"indexedChars\":3e0}", Some("1")),
      (
        "{\"content\":\"BODY_SENTINEL\",\"totalChars\":9223372036854775808}",
        Some("1"),
      ),
      ("{\"content\":\"BODY_SENTINEL\",\"content\":\"second\"}", Some("1")),
      ("{\"content\":\"BODY_SENTINEL\"}", None),
      ("{\"content\":\"BODY_SENTINEL\"}", Some("")),
      ("{\"content\":\"BODY_SENTINEL\"}", Some("1,1")),
      ("{\"content\":\"BODY_SENTINEL\"}", Some("-1")),
      ("{\"content\":\"BODY_SENTINEL\"}", Some("9223372036854775808")),
    ] {
    with_groups(
      (req, conn) => {
        match req.path {
          "/api/users/0/items/ABCD2345" =>
            fulltext_response(
              conn,
              fulltext_attachment_detail(),
              version=Some("41"),
            )
          "/api/users/0/items/ABCD2345/fulltext" =>
            fulltext_response(conn, body, version~)
          _ => fail("unexpected resource request")
        }
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(
            client
            .personal_library()
            .fulltext()
            .get(@zotctl.ItemKey::parse("ABCD2345")),
          )
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(200))
        assert_false(Repr(f).to_string().contains("BODY_SENTINEL"))
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Z103 Fulltext::get never requests cache after unverified or nonattachment detail" {
  for
    (status, identity, item_type, expected) in [
      (200, Some("groups-fixture"), "book", "InputError"),
      (200, None, "attachment", "InvalidResponse"),
      (200, Some(""), "attachment", "InvalidResponse"),
      (
        200,
        Some("groups-fixture,groups-fixture"),
        "attachment",
        "InvalidResponse",
      ),
      (200, Some("other"), "attachment", "InstanceChanged"),
      (304, Some("groups-fixture"), "attachment", "InvalidResponse"),
      (401, Some("groups-fixture"), "attachment", "AuthRequired"),
    ] {
    with_groups(
      (req, conn) => {
        assert_eq(req.path, "/api/users/0/items/ABCD2345")
        fulltext_response(
          conn,
          if status == 304 {
            ""
          } else {
            fulltext_attachment_detail(item_type~)
          },
          version=Some("41"),
          status~,
          identity~,
        )
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(
            client
            .personal_library()
            .fulltext()
            .get(@zotctl.ItemKey::parse("ABCD2345")),
          )
        })
        assert_eq(Repr(f.reason).to_string(), expected)
        assert_eq(f.http_status, Some(status))
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/items/ABCD2345",
        ])
      },
    )
  }
}

///|
async test "Z103 Z107 fulltext shares exact-route cooldown and error mapping without following redirects" {
  for changes in [true, false] {
    for
      (status, expected) in [
        (302, "HttpError"),
        (401, "AuthRequired"),
        (412, "InstanceChanged"),
        (501, "UnsupportedVersion"),
        (503, "HttpError"),
      ] {
      let resource = if changes {
        "/api/users/0/fulltext?since=0"
      } else {
        "/api/users/0/items/ABCD2345/fulltext"
      }
      with_groups(
        (req, conn) => {
          check_item_request(req, None)
          assert_eq(conn.read_all(), b"")
          match req.path {
            "/api/users/0/items/ABCD2345" if !changes =>
              fulltext_response(
                conn,
                fulltext_attachment_detail(),
                version=Some("41"),
              )
            path if path == resource => {
              conn.send_response(status, "PRIVATE_STATUS", extra_headers={
                "Zotero-Server-ID": "groups-fixture",
                "Retry-After": "0",
                "Location": "/api/private-redirect-target",
              })
              conn.text.write("BODY_SENTINEL")
            }
            _ => fail("unexpected resource request")
          }
        },
        (client, requests) => {
          let fulltext = client.personal_library().fulltext()
          let f = expect_failure(() => {
            if changes {
              ignore(fulltext.changes(0))
            } else {
              ignore(fulltext.get(@zotctl.ItemKey::parse("ABCD2345")))
            }
          })
          assert_eq(Repr(f.reason).to_string(), expected)
          assert_eq(f.http_status, Some(status))
          assert_false(Repr(f).to_string().contains("BODY_SENTINEL"))
          let wanted = ["/api/"]
          if !changes {
            wanted.push("/api/users/0/items/ABCD2345")
          }
          wanted.push(resource)
          if status == 503 {
            wanted.push(resource)
            wanted.push(resource)
          }
          assert_eq(requests.map(req => req.path), wanted)
        },
      )
    }
  }
}

///|
async test "Z103 fulltext rejects actual duplicate wire identity and version fields" {
  let item = fulltext_attachment_detail()
  for
    (detail, status, header) in [
      (true, 404, "zotero-server-id: groups-fixture\r\n"),
      (true, 404, "zotero-server-id:\r\n"),
      (false, 404, "zotero-server-id: groups-fixture\r\n"),
      (false, 404, "zotero-server-id:\r\n"),
      (false, 200, "zotero-server-id: groups-fixture\r\n"),
      (false, 200, "last-modified-version: 41\r\n"),
    ] {
    let mut attempt = 0
    with_raw_group_service(
      conn => {
        attempt += 1
        if !detail && attempt == 1 {
          conn.write(
            @utf8.encode(
              "HTTP/1.1 200 OK\r\nZotero-Server-ID: groups-fixture\r\nLast-Modified-Version: 41\r\nContent-Length: \{item.length()}\r\nConnection: close\r\n\r\n\{item}",
            ),
          )
        } else {
          let body = "{\"content\":\"BODY_SENTINEL\"}"
          conn.write(
            @utf8.encode(
              "HTTP/1.1 \{status} Private\r\nZotero-Server-ID: groups-fixture\r\nLast-Modified-Version: 41\r\n\{header}Content-Length: \{body.length()}\r\nConnection: close\r\n\r\n\{body}",
            ),
          )
        }
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(
            client
            .personal_library()
            .fulltext()
            .get(@zotctl.ItemKey::parse("ABCD2345")),
          )
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(status))
        let wanted = [
          "GET /api/ HTTP/1.1", "GET /api/users/0/items/ABCD2345 HTTP/1.1",
        ]
        if !detail {
          wanted.push("GET /api/users/0/items/ABCD2345/fulltext HTTP/1.1")
        }
        assert_eq(requests, wanted)
      },
    )
  }
}
