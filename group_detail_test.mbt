///|
async fn with_raw_group_service(
  respond : async (@socket.Tcp) -> Unit,
  run : async (@zotctl.Client, Array[String]) -> Unit,
  inspect_detail? : (String) -> Unit raise,
) -> Unit {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let requests = []
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true) <| () => {
        for ;; {
          let conn = server.accept()
          defer conn.close()
          guard conn.read_until(b"\r\n\r\n") is Some(raw) else {
            fail("expected complete request headers")
          }
          let request = @utf8.decode(raw)
          let line = request.split("\r\n").next().unwrap()
          requests.push(line.to_owned())
          if line == "GET /api/ HTTP/1.1" {
            conn.write(
              b"HTTP/1.1 200 OK\r\nX-Zotero-Version: 10.0.11\r\nZotero-API-Version: 3\r\nZotero-Schema-Version: 44\r\nZotero-Server-ID: groups-fixture\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
          } else {
            if inspect_detail is Some(inspect) {
              inspect(request)
            }
            respond(conn)
          }
        }
      }
      run(
        @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
        requests,
      )
    }
  })
}

///|
async fn send_bad_group_version_header(
  conn : @socket.Tcp,
  status : Int32,
) -> Unit {
  conn.write(@utf8.encode("HTTP/1.1 \{status} fixture-private-text\r\n"))
  conn.write(
    b"Zotero-Server-ID: groups-fixture\r\nLast-Modified-Version: \xffgroup-header-marker\r\nConnection: close\r\n\r\n{\"id\":7,\"version\":2,\"data\":{\"id\":7,\"version\":2,\"name\":\"group-body-marker\"}}",
  )
}

///|
async fn expect_undelivered_group_response(status : Int32) -> Unit {
  with_raw_group_service(conn => send_bad_group_version_header(conn, status), (
    client,
    requests,
  ) => {
    let id = @zotctl.GroupId::parse("7")
    let f = expect_failure(() => ignore(client.get_group(id)))
    let diagnostic = "\{Repr(f)}"
    guard f.reason is InvalidResponse else {
      fail("\{diagnostic}, requests: \{Repr(requests)}")
    }
    assert_eq(f.operation, "groups.get")
    assert_true(
      f.http_status is None &&
      f.item_key is None &&
      f.retry_after_seconds is None,
    )
    for
      marker in [
        "fixture-private-text", "group-header-marker", "group-body-marker",
      ] {
      assert_false(diagnostic.contains(marker))
    }
    assert_eq(requests, [
      "GET /api/ HTTP/1.1", "GET /api/users/0/groups/7 HTTP/1.1",
    ])
  })
}

///|
async test "Z012 malformed UTF-8 in a 200 response header has no delivered status or retry" {
  expect_undelivered_group_response(200)
}

///|
async test "Z012 malformed UTF-8 in a 404 response header has no delivered status or retry" {
  expect_undelivered_group_response(404)
}

///|
async test "Z012 an interrupted detail response keeps the Connection error and retries" {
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
        let id = @zotctl.GroupId::parse("7")
        let f = expect_failure(() => ignore(client.get_group(id)))
        assert_true(f.reason is Connection)
        assert_eq(f.operation, "groups.get")
        assert_eq(f.http_status, status)
        let detail = "GET /api/users/0/groups/7 HTTP/1.1"
        assert_eq(requests, ["GET /api/ HTTP/1.1", detail, detail, detail])
      },
    )
  }
}

///|
async test "Z012 header error handling does not change group list transport errors or retries" {
  with_raw_group_service(conn => send_bad_group_version_header(conn, 200), (
    client,
    requests,
  ) => {
    let f = expect_failure(() => ignore(client.list_groups()))
    assert_true(f.reason is Connection && f.http_status is None)
    assert_eq(f.operation, "groups.list")
    let page = "GET /api/users/0/groups?start=0&limit=20 HTTP/1.1"
    assert_eq(requests, ["GET /api/ HTTP/1.1", page, page, page])
  })
}

///|
async test "Z012 reads the exact group ID without scanning pages or following links" {
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/groups?start=0&limit=20" => {
          conn.send_response(200, "OK", extra_headers={ "Total-Results": "1" })
          conn.text.write("[\{group_row("7", "0")}]")
        }
        "/api/users/0/groups/9007199254740993" => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "09223372036854775807",
            "Zotero-Server-ID": "groups-fixture",
            "Link": "</api/not-a-group>; rel=\"alternate\"",
          })
          conn.text.write(group_row("9007199254740993", "9223372036854775807"))
        }
        "/api/users/0/groups/7" => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "0",
          })
          let body =
            #|{"id":7,"version":0,"data":{"id":7,"version":0,"name":"Group Seven"},"links":{"self":{"href":"/api/not-a-group"}}}
          conn.text.write(body)
        }
        _ => fail("unexpected group route")
      }
    },
    (client, requests) => {
      let group = client.get_group(@zotctl.GroupId::parse("9007199254740993"))
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/groups/9007199254740993",
      ])
      assert_eq(group.id.0, 9007199254740993L)
      assert_eq(group.version.0, 9223372036854775807L)
      assert_eq(group.name, " 中文群组 ")
      assert_eq(group.server_id.0, "groups-fixture")
      assert_true(group.raw is { "meta": { "unknown": true, .. }, .. })
      assert_eq(
        group.raw.stringify(),
        group_row("9007199254740993", "9223372036854775807"),
      )
      guard client.list_groups().entries is [listed] else {
        fail("expected one listed group")
      }
      let detail = client.get_group(listed.id)
      assert_eq(detail.id.0, 7L)
      assert_eq(detail.version.0, 0L)
      assert_eq(detail.server_id.0, "groups-fixture")
      assert_true(
        detail.raw
        is { "links": { "self": { "href": "/api/not-a-group", .. }, .. }, .. },
      )
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/groups/9007199254740993", "/api/users/0/groups?start=0&limit=20",
        "/api/users/0/groups/7",
      ])
      for req in requests {
        assert_true(req.meth is Get)
        assert_eq(req.headers.get("Content-Length").unwrap_or("0"), "0")
        for
          name in [
            "Transfer-Encoding", "Authorization", "Zotero-API-Key", "Zotero-Write-Token",
            "Cookie", "If-Modified-Since-Version", "If-Unmodified-Since-Version",
            "If-Match", "If-None-Match", "If-Modified-Since", "If-Unmodified-Since",
            "If-Range",
          ] {
          assert_eq(req.headers.get(@http.CaseInsensitiveString(name)), None)
        }
      }
      assert_true(requests[0].headers.get("Zotero-Server-ID") is None)
      for req in requests[1:] {
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      }
    },
  )
}

///|
async fn expect_group_detail_failure(
  read : async () -> Unit,
  has_reason : (@zotctl.Reason) -> Bool,
  status : Int32,
  delay~ : BigInt? = None,
  operation~ : String = "groups.get",
) -> Unit {
  let f = expect_failure(read)
  assert_true(has_reason(f.reason))
  assert_eq(f.operation, operation)
  assert_eq(f.http_status, Some(status))
  assert_true(f.item_key is None)
  assert_eq(f.retry_after_seconds, delay)
  let text = "\{Repr(f)}"
  assert_false(text.contains("fixture-private-text"))
  assert_false(text.contains("fixture-private-body"))
}

///|
async test "Z012 rejects an otherwise valid group for the wrong ID" {
  with_groups(
    (_, conn) => {
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": "2",
      })
      conn.text.write(group_row("9007199254740992", "2"))
    },
    (client, requests) => {
      let id = @zotctl.GroupId::parse("9007199254740993")
      expect_group_detail_failure(
        () => ignore(client.get_group(id)),
        reason => reason is InvalidResponse,
        200,
      )
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/groups/9007199254740993",
      ])
    },
  )
}

///|
async test "Z012 requires an exact ASCII decimal Int64 version header matching the group" {
  for
    header in [
      None,
      Some(""),
      Some("-0"),
      Some("+9007199254740993"),
      Some("9007199254740993.0"),
      Some("9e15"),
      Some("９"),
      Some("9223372036854775808"),
      Some("9007199254740992"),
    ] {
    with_groups(
      (_, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = Map([])
        if header is Some(value) {
          headers["Last-Modified-Version"] = value
        }
        conn.send_response(200, "OK", extra_headers=headers)
        conn.text.write(group_row("7", "9007199254740993"))
      },
      (client, requests) => {
        let id = @zotctl.GroupId::parse("7")
        expect_group_detail_failure(
          () => ignore(client.get_group(id)),
          reason => reason is InvalidResponse,
          200,
        )
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/groups/7",
        ])
      },
    )
  }
}

///|
async test "Z012 rejects malformed JSON or inconsistent group metadata as InvalidResponse" {
  let good = group_row("7", "2")
  let bodies = [
    @utf8.encode("[\{good}]"),
    @utf8.encode("\{good}\{good}"),
    @utf8.encode(good.replace(old="\"id\":7", new="\"id\":7,\"id\":7")),
    @utf8.encode(
      good.replace(old="\"version\":2,\"name\"", new="\"version\":3,\"name\""),
    ),
    @utf8.encode(
      good.replace(old="\"data\":{\"id\":7", new="\"data\":{\"id\":8"),
    ),
    @utf8.encode(
      good.replace(old="\"name\":\" 中文群组 \"", new="\"name\":null"),
    ),
    @utf8.encode(good.replace(old=" 中文群组 ", new="")),
    @utf8.encode(good.replace(old=" 中文群组 ", new=" \\t\\n　")),
    @utf8.encode(good.replace(old=" 中文群组 ", new="a\\u0000b")),
    b"{",
    b"{\"id\":7,\"version\":2,\"data\":{\"id\":7,\"version\":2,\"name\":\"\xff\"}}",
  ]
  for token in ["\"7\"", "7.0", "7e0", "-7", "0", "9223372036854775808"] {
    bodies.push(@utf8.encode(group_row(token, "2")))
  }
  for token in ["\"2\"", "2.0", "2e0", "-2", "-0", "9223372036854775808"] {
    bodies.push(@utf8.encode(group_row("7", token)))
  }
  for body in bodies {
    with_groups(
      (_, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Last-Modified-Version": "2",
        })
        conn.write(body)
      },
      (client, requests) => {
        let id = @zotctl.GroupId::parse("7")
        expect_group_detail_failure(
          () => ignore(client.get_group(id)),
          reason => reason is InvalidResponse,
          200,
        )
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/groups/7",
        ])
      },
    )
  }
}

///|
async test "Z012 a changed instance wins over 404 or 503 and cannot throttle the bound client" {
  for
    (status, retry_after) in [(404, None), (503, Some("0")), (503, Some("60"))] {
    let mut attempts = 0
    with_groups(
      (req, conn) => {
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        attempts += 1
        if attempts == 1 {
          let headers : Map[@http.CaseInsensitiveString, String] = {
            "Zotero-Server-ID": "changed-fixture",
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
            "Zotero-Server-ID": "groups-fixture",
          })
          conn.text.write(group_row("7", "2"))
        }
      },
      (client, requests) => {
        let id = @zotctl.GroupId::parse("7")
        expect_group_detail_failure(
          () => ignore(client.get_group(id)),
          reason => reason is InstanceChanged,
          status,
        )
        assert_eq(attempts, 1)
        assert_eq(client.get_group(id).server_id.0, "groups-fixture")
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/groups/7", "/api/users/0/groups/7",
        ])
      },
    )
  }
}

///|
async test "Z012 same-instance 503 retries only the requested detail and maps a final 412" {
  for final_status in [200, 412] {
    let mut attempts = 0
    with_groups(
      (req, conn) => {
        assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
        assert_eq(req.headers.get("If-Range"), None)
        attempts += 1
        if attempts == 1 {
          conn.send_response(503, "fixture-private-text", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
            "Retry-After": "0",
          })
        } else if final_status == 200 {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "2",
            "Zotero-Server-ID": "groups-fixture",
          })
          conn.text.write(group_row("7", "2"))
        } else {
          conn.send_response(final_status, "fixture-private-text")
        }
      },
      (client, requests) => {
        let id = @zotctl.GroupId::parse("7")
        if final_status == 200 {
          assert_eq(client.get_group(id).id.0, 7L)
        } else {
          expect_group_detail_failure(
            () => ignore(client.get_group(id)),
            reason => reason is InstanceChanged,
            412,
          )
        }
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/groups/7", "/api/users/0/groups/7",
        ])
      },
    )
  }
}

///|
let group_detail_statuses : Array[(Int32, (@zotctl.Reason) -> Bool)] = [
  (201, reason => reason is HttpError),
  (204, reason => reason is HttpError),
  (302, reason => reason is HttpError),
  (304, reason => reason is InvalidResponse),
  (401, reason => reason is AuthRequired),
  (403, reason => reason is HttpError),
  (404, reason => reason is HttpError),
  (412, reason => reason is InstanceChanged),
  (501, reason => reason is UnsupportedVersion),
]

///|
async test "Z012 maps ordinary detail errors without treating 404 as item NotFound" {
  for (status, expected) in group_detail_statuses {
    with_groups(
      (_, conn) => {
        conn.send_response(status, "fixture-private-text")
        if status != 204 && status != 304 {
          conn.write(b"fixture-private-body")
        }
      },
      (client, requests) => {
        let id = @zotctl.GroupId::parse("7")
        expect_group_detail_failure(
          () => ignore(client.get_group(id)),
          expected,
          status,
        )
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/groups/7",
        ])
      },
    )
  }
}

///|
async test "Z012 discovery failure retains the root diagnostic and stops before detail" {
  with_groups(
    (_, _) => fail("unexpected group request after discovery failure"),
    (client, requests) => {
      let id = @zotctl.GroupId::parse("7")
      expect_group_detail_failure(
        () => ignore(client.get_group(id)),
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
async test "Z012 same-instance 503 with long Retry-After blocks a new client without requests" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let base_url = "http://\{server.local_addr()}/api/"
  with_groups(
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      conn.send_response(503, "fixture-private-text", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Retry-After": "60",
      })
      conn.write(b"fixture-private-body")
    },
    (client, requests) => {
      let id = @zotctl.GroupId::parse("7")
      expect_group_detail_failure(
        () => ignore(client.get_group(id)),
        reason => reason is HttpError,
        503,
        delay=Some(60N),
      )
      let expected = ["/api/", "/api/users/0/groups/7"]
      assert_eq(requests.map(req => req.path), expected)
      let other = @zotctl.Client::new(base_url~)
      let f = expect_failure(() => ignore(other.get_group(id)))
      assert_true(f.reason is HttpError)
      assert_eq(f.operation, "server_info")
      assert_true(f.http_status is None && f.item_key is None)
      assert_true(f.retry_after_seconds is Some(n) && n > 30 && n <= 60)
      assert_eq(requests.map(req => req.path), expected)
    },
    server~,
  )
}
