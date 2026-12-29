///|
async test "Z013 selects group metadata offline and alternates with personal reads on one binding" {
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/9007199254740993" => {
          assert_group_library_request(req, conn)
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "9007199254740995",
          })
          conn.text.write(group_row("9007199254740993", "9007199254740995"))
        }
        "/api/users/0/groups?start=0&limit=1" => {
          conn.send_response(200, "OK", extra_headers={ "Total-Results": "1" })
          conn.text.write("[\{group_row("7", "0")}]")
        }
        "/api/groups/7" => {
          assert_group_library_request(req, conn)
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "0",
            "Zotero-Server-ID": "groups-fixture",
          })
          conn.text.write(group_row("7", "0"))
        }
        "/api/users/0/items/ABCD2345" => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "2",
            "Zotero-Server-ID": "groups-fixture",
          })
          let body =
            #|{"key":"ABCD2345","version":2,"library":{"type":"user","id":0},"data":{"key":"ABCD2345","version":2,"itemType":"note","note":"example"}}
          conn.text.write(body)
        }
        _ => fail("unexpected library request")
      }
    },
    (client, requests) => {
      let library = client.group_library(
        @zotctl.GroupId::parse("9007199254740993"),
      )
      ignore(library.items())
      ignore(library.notes())
      let personal = client.personal_library()
      assert_true(requests.is_empty())
      let group = library.group_info()
      assert_eq(group.id.0, 9007199254740993L)
      assert_eq(group.version.0, 9007199254740995L)
      assert_eq(group.server_id.0, "groups-fixture")
      assert_true(group.raw is { "meta": { "unknown": True, .. }, .. })
      guard client.list_groups(limit=1).entries is [listed] else {
        fail("expected one listed group")
      }
      let other = client.group_library(listed.id).group_info()
      assert_eq(other.id.0, 7L)
      assert_eq(other.version.0, 0L)
      assert_eq(other.server_id.0, "groups-fixture")
      let item = personal.items().get(@zotctl.ItemKey::parse("ABCD2345"))
      assert_true(item.library is Personal)
      assert_eq(item.server_id.0, "groups-fixture")
      let again = library.group_info()
      assert_eq(again.id.0, group.id.0)
      assert_eq(again.server_id.0, group.server_id.0)
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/groups/9007199254740993", "/api/users/0/groups?start=0&limit=1",
        "/api/groups/7", "/api/users/0/items/ABCD2345", "/api/groups/9007199254740993",
      ])
    },
  )
}

///|
async fn assert_group_library_request(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  assert_true(req.meth is Get)
  assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
  assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
  for
    name in [
      "If-Modified-Since-Version", "If-Unmodified-Since-Version", "If-Modified-Since",
      "If-None-Match", "If-Match", "If-Unmodified-Since", "If-Range", "Authorization",
      "Cookie", "Zotero-API-Key", "Zotero-Write-Token", "Content-Length", "Transfer-Encoding",
    ] {
    assert_eq(req.headers.get(@http.CaseInsensitiveString(name)), None)
  }
  assert_eq(conn.read_all(), b"")
}

///|
async test "Z013 rejects group_info on a personal library before discovery" {
  with_groups((_, _) => fail("unexpected library request"), (client, requests) => {
    expect_library_input("library.group_info", () => {
      ignore(client.personal_library().group_info())
    })
    assert_true(requests.is_empty())
  })
}

///|
async fn expect_library_input(
  operation : String,
  act : async () -> Unit,
) -> Unit {
  let f = expect_failure(act)
  assert_true(f.reason is InputError)
  assert_eq(f.operation, operation)
  assert_true(
    f.http_status is None && f.item_key is None && f.retry_after_seconds is None,
  )
}

///|
async test "Z013 rejects malformed raw HTTP response headers without status or retry" {
  for status in [200, 404, 503] {
    with_raw_group_service(
      conn => send_bad_group_version_header(conn, status),
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        let f = expect_failure(() => ignore(library.group_info()))
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.operation, "library.group_info")
        assert_true(
          f.http_status is None &&
          f.item_key is None &&
          f.retry_after_seconds is None,
        )
        let text = "\{Repr(f)}"
        for
          marker in [
            "fixture-private-text", "group-header-marker", "group-body-marker",
          ] {
          assert_false(text.contains(marker))
        }
        assert_eq(requests, ["GET /api/ HTTP/1.1", "GET /api/groups/7 HTTP/1.1"])
      },
      inspect_detail=assert_raw_group_library_request,
    )
  }
}

///|
fn assert_raw_group_library_request(request : String) -> Unit raise {
  let lines = request.to_lower().split("\r\n").to_array()
  assert_eq(lines[0], "get /api/groups/7 http/1.1")
  assert_true(lines.any(line => line == "zotero-server-id: groups-fixture"))
  assert_true(lines.any(line => line == "zotero-api-version: 3"))
  for line in lines[1:] {
    for
      prefix in [
        "if-", "authorization:", "cookie:", "zotero-api-key:", "zotero-write-token:",
        "content-length:", "transfer-encoding:",
      ] {
      assert_false(line.has_prefix(prefix))
    }
  }
}

///|
async test "Z013 requires consistent response ID and sync versions with strict JSON" {
  let good = group_row("7", "9007199254740993")
  for
    (header, body) in [
      (
        Some("9007199254740993"),
        @utf8.encode(group_row("8", "9007199254740993")),
      ),
      (
        Some("9007199254740993"),
        @utf8.encode(
          good.replace(old="\"data\":{\"id\":7", new="\"data\":{\"id\":8"),
        ),
      ),
      (
        Some("9007199254740993"),
        @utf8.encode(
          good.replace(
            old="\"version\":9007199254740993,\"name\"",
            new="\"version\":9007199254740992,\"name\"",
          ),
        ),
      ),
      (
        Some("9007199254740993"),
        @utf8.encode(
          good.replace(
            old="\"version\":9007199254740993,\"name\"",
            new="\"version\":\"9007199254740993\",\"name\"",
          ),
        ),
      ),
      (None, @utf8.encode(good)),
      (Some("+9007199254740993"), @utf8.encode(good)),
      (Some("9223372036854775808"), @utf8.encode(good)),
      (Some("9007199254740992"), @utf8.encode(good)),
      (
        Some("9007199254740993"),
        @utf8.encode(good.replace(old="\"id\":7", new="\"id\":7,\"id\":7")),
      ),
      (
        Some("2"),
        b"{\"id\":7,\"version\":2,\"data\":{\"id\":7,\"version\":2,\"name\":\"\xff\"}}",
      ),
      (Some("2"), b"{"),
    ] {
    with_groups(
      (req, conn) => {
        assert_group_library_request(req, conn)
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        if header is Some(value) {
          headers["Last-Modified-Version"] = value
        }
        conn.send_response(200, "OK", extra_headers=headers)
        conn.write(body)
      },
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        expect_group_detail_failure(
          () => ignore(library.group_info()),
          r => r is InvalidResponse,
          200,
          operation="library.group_info",
        )
        assert_eq(requests.map(req => req.path), ["/api/", "/api/groups/7"])
      },
    )
  }
}

///|
async test "Z013 a foreign instance wins over status and does not publish cooldown or rebind" {
  for (status, retry_after) in [(200, None), (404, None), (503, Some("60"))] {
    let mut attempts = 0
    with_groups(
      (req, conn) => {
        assert_group_library_request(req, conn)
        attempts += 1
        if attempts == 1 {
          let headers : Map[@http.CaseInsensitiveString, String] = {
            "Zotero-Server-ID": "foreign-fixture",
          }
          if retry_after is Some(delay) {
            headers["Retry-After"] = delay
          }
          conn.send_response(
            status,
            "fixture-private-text",
            extra_headers=headers,
          )
          conn.write(b"fixture-private-body")
        } else {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "2",
          })
          conn.text.write(group_row("7", "2"))
        }
      },
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        expect_group_detail_failure(
          () => ignore(library.group_info()),
          r => r is InstanceChanged,
          status,
          operation="library.group_info",
        )
        assert_eq(attempts, 1)
        assert_eq(library.group_info().server_id.0, "groups-fixture")
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/groups/7", "/api/groups/7",
        ])
      },
    )
  }
}

///|
async test "Z013 same-instance long backoff blocks another client on the same service" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let base_url = "http://\{server.local_addr()}/api/"
  with_groups(
    (req, conn) => {
      assert_group_library_request(req, conn)
      conn.send_response(503, "fixture-private-text", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Retry-After": "60",
      })
      conn.write(b"fixture-private-body")
    },
    (client, requests) => {
      let id = @zotctl.GroupId::parse("7")
      expect_group_detail_failure(
        () => ignore(client.group_library(id).group_info()),
        r => r is HttpError,
        503,
        delay=Some(60N),
        operation="library.group_info",
      )
      let paths = ["/api/", "/api/groups/7"]
      assert_eq(requests.map(req => req.path), paths)
      let other = @zotctl.Client::new(base_url~)
      let f = expect_failure(() => ignore(other.group_library(id).group_info()))
      assert_true(
        f.reason is HttpError && f.http_status is None && f.item_key is None,
      )
      assert_eq(f.operation, "server_info")
      assert_true(f.retry_after_seconds is Some(n) && n > 30 && n <= 60)
      assert_eq(requests.map(req => req.path), paths)
    },
    server~,
  )
}

///|
async test "Z013 same-instance zero backoff retries only the group shorthand" {
  let mut attempts = 0
  with_groups(
    (req, conn) => {
      assert_group_library_request(req, conn)
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "fixture-private-text", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Retry-After": "0",
        })
      } else {
        conn.send_response(200, "OK", extra_headers={
          "Last-Modified-Version": "2",
        })
        conn.text.write(group_row("7", "2"))
      }
    },
    (client, requests) => {
      let group = client.group_library(@zotctl.GroupId::parse("7")).group_info()
      assert_eq(group.server_id.0, "groups-fixture")
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/groups/7", "/api/groups/7",
      ])
    },
  )
}

///|
async test "Z013 maps ordinary statuses without falling back to another route" {
  for (status, expected) in group_detail_statuses {
    with_groups(
      (req, conn) => {
        assert_group_library_request(req, conn)
        conn.send_response(status, "fixture-private-text")
        if status != 204 && status != 304 {
          conn.write(b"fixture-private-body")
        }
      },
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        expect_group_detail_failure(
          () => ignore(library.group_info()),
          expected,
          status,
          operation="library.group_info",
        )
        assert_eq(requests.map(req => req.path), ["/api/", "/api/groups/7"])
      },
    )
  }
}

///|
async test "Z013 discovery failure keeps the root diagnostic and sends no detail request" {
  with_groups(
    (_, _) => fail("unexpected group shorthand after failed discovery"),
    (client, requests) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      expect_group_detail_failure(
        () => ignore(library.group_info()),
        reason => reason is ApiDisabled,
        403,
        operation="server_info",
      )
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    root=403,
  )
}

///|
async test "Z013 incomplete detail responses keep Connection and retry only the shorthand" {
  for status in [None, Some(200)] {
    with_raw_group_service(
      conn => {
        if status is Some(_) {
          conn.write(
            b"HTTP/1.1 200 OK\r\nZotero-Server-ID: groups-fixture\r\nLast-Modified-Version: 2\r\nContent-Length: 100\r\nConnection: close\r\n\r\n{}",
          )
        }
      },
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        let f = expect_failure(() => ignore(library.group_info()))
        assert_true(
          f.reason is Connection &&
          f.item_key is None &&
          f.retry_after_seconds is None,
        )
        assert_eq(f.http_status, status)
        assert_eq(f.operation, "library.group_info")
        let detail = "GET /api/groups/7 HTTP/1.1"
        assert_eq(requests, ["GET /api/ HTTP/1.1", detail, detail, detail])
      },
      inspect_detail=assert_raw_group_library_request,
    )
  }
}
