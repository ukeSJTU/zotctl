///|
test "Z011 GroupId parses canonical positive Int64 and hides bad input" {
  assert_eq(@zotctl.GroupId::parse("1").0, 1L)
  assert_eq(
    @zotctl.GroupId::parse("9223372036854775807").0,
    9223372036854775807L,
  )
  for
    value in [
      "", "0", "01", "-1", "+1", " 1", "1\n", "١", "1a", "9223372036854775808",
      "private-marker",
    ] {
    try @zotctl.GroupId::parse(value) catch {
      @zotctl.ClientError(f) => {
        assert_true(f.reason is InputError)
        assert_eq(f.operation, "group_id")
        assert_true(f.item_key is None && f.http_status is None)
        assert_true(f.retry_after_seconds is None)
      }
    } noraise {
      _ => fail("accepted invalid group ID")
    }
  }
}

///|
async fn with_groups(
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader]) -> Unit,
  root~ : Int32 = 200,
  instance~ : String = "groups-fixture",
  server? : @http.Server,
) -> Unit {
  let server = match server {
    Some(server) => server
    None => @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  }
  let requests = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        requests.push(req)
        if req.path == "/api/" {
          conn.send_response(root, "fixture-private-text", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "Zotero-Server-ID": instance,
          })
        } else {
          respond(req, conn)
        }
        conn.end_response()
      })
    }
    run(
      @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
      requests,
    )
  }
}

///|
async test "Z011 invalid bounds fail before discovery" {
  with_groups((_, _) => fail("unexpected group request"), (client, requests) => {
    for (start, limit) in [(-1, 20), (0, 0), (0, -1)] {
      let f = expect_failure(() => ignore(client.list_groups(start~, limit~)))
      assert_true(f.reason is InputError)
      assert_eq(f.operation, "groups.list")
      assert_true(
        f.item_key is None &&
        f.http_status is None &&
        f.retry_after_seconds is None,
      )
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Z011 reads empty pages without using library versions" {
  with_groups(
    (req, conn) => {
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Total-Results": "0",
      }
      match req.path {
        "/api/users/0/groups?start=0&limit=1" =>
          headers["Last-Modified-Version"] = "42"
        "/api/users/0/groups?start=0&limit=2" =>
          headers["Last-Modified-Version"] = "ignored"
        _ => ()
      }
      conn.send_response(200, "OK", extra_headers=headers)
      conn.write(b"[]")
    },
    (client, requests) => {
      let first = client.list_groups()
      let second = client.list_groups(limit=1)
      let third = client.list_groups(limit=2)
      for (p, limit) in [(first, 20), (second, 1), (third, 2)] {
        assert_true(p.entries.is_empty() && p.next_start is None)
        assert_eq((p.start, p.limit, p.total), (0, limit, 0))
      }
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/groups?start=0&limit=20", "/api/users/0/groups?start=0&limit=1",
        "/api/users/0/groups?start=0&limit=2",
      ])
      for req in requests {
        assert_true(req.meth is Get)
        assert_true(req.headers.get("Authorization") is None)
        assert_true(req.headers.get("Zotero-API-Key") is None)
        assert_true(req.headers.get("Zotero-Write-Token") is None)
        assert_true(req.headers.get("If-Modified-Since-Version") is None)
        assert_true(req.headers.get("If-Unmodified-Since-Version") is None)
        assert_eq(req.headers.get("Content-Length").unwrap_or("0"), "0")
        assert_true(req.headers.get("Transfer-Encoding") is None)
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
fn group_row(id : String, version : String) -> String {
  "{\"id\":\{id},\"version\":\{version},\"data\":{\"id\":\{id},\"version\":\{version},\"name\":\" 中文群组 \"},\"meta\":{\"unknown\":true}}"
}

///|
async test "Z011 preserves ordered group IDs, names, sync versions and unknown data" {
  with_groups(
    (_, conn) => {
      conn.send_response(200, "OK", extra_headers={ "Total-Results": "2" })
      conn.text.write(
        "[\{group_row("9007199254740993", "9223372036854775807")},\{group_row("3", "0")}]",
      )
    },
    (client, _) => {
      let p = client.list_groups()
      let keys : Array[@zotctl.GroupId] = p.entries.map(g => g.id)
      let versions : Array[@zotctl.GroupMetadataVersion] = p.entries.map(g => {
        g.version
      })
      assert_eq(keys.map(k => k.0), [9007199254740993L, 3L])
      assert_eq(versions.map(v => v.0), [9223372036854775807L, 0L])
      for entry in p.entries {
        assert_eq(entry.name, " 中文群组 ")
        assert_eq(entry.server_id.0, "groups-fixture")
        assert_true(entry.raw is { "meta": { "unknown": true, .. }, .. })
      }
      assert_true(p.entries[0].raw.stringify().contains("9007199254740993"))
    },
  )
}

///|
async fn expect_group_failure(
  read : async () -> Unit,
  has_reason : (@zotctl.Reason) -> Bool,
  status : Int32,
) -> Unit {
  let f = expect_failure(read)
  assert_true(has_reason(f.reason))
  assert_eq(f.operation, "groups.list")
  assert_eq(f.http_status, Some(status))
  assert_true(f.item_key is None && f.retry_after_seconds is None)
}

///|
async test "Z011 rejects malformed whole group pages without partial results" {
  let good = group_row("4", "0")
  let bad = group_row("8", "9")
  let invalid_rows = [
    "null",
    "{}",
    bad.replace(old="\"id\":8", new="\"id\":8,\"id\":8"),
    bad.replace(old="\"name\":\" 中文群组 \"", new="\"name\":null"),
    bad.replace(old=" 中文群组 ", new=""),
    bad.replace(old=" 中文群组 ", new=" \\t\\n　"),
    bad.replace(old=" 中文群组 ", new="a\\u0000b"),
    bad.replace(
      old="\"id\":8,\"version\":9,\"name\"",
      new="\"id\":7,\"version\":9,\"name\"",
    ),
    bad.replace(old="\"version\":9,\"name\"", new="\"version\":10,\"name\""),
    bad.replace(
      old="\"id\":8,\"version\":9,\"name\"",
      new="\"version\":9,\"name\"",
    ),
    bad.replace(old="\"version\":9,\"name\"", new="\"name\""),
  ]
  for token in ["\"8\"", "8.0", "8e0", "-8", "-0", "08", "9223372036854775808"] {
    invalid_rows.push(group_row(token, "9"))
    invalid_rows.push(group_row("8", token))
  }
  invalid_rows.push(group_row("0", "9"))
  let invalid_bodies = invalid_rows.map(row => @utf8.encode("[\{good},\{row}]"))
  invalid_bodies.push(b"{}")
  invalid_bodies.push(b"[")
  invalid_bodies.push(
    b"[{\"id\":1,\"version\":0,\"data\":{\"id\":1,\"version\":0,\"name\":\"\xff\"}},{\"id\":2,\"version\":0,\"data\":{\"id\":2,\"version\":0,\"name\":\"ok\"}}]",
  )
  for body in invalid_bodies {
    with_groups(
      (_, conn) => {
        conn.send_response(200, "OK", extra_headers={ "Total-Results": "2" })
        conn.write(body)
      },
      (client, requests) => {
        expect_group_failure(
          () => ignore(client.list_groups()),
          reason => reason is InvalidResponse,
          200,
        )
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z011 rejects duplicate group IDs across a single page" {
  with_groups(
    (_, conn) => {
      conn.send_response(200, "OK", extra_headers={ "Total-Results": "2" })
      conn.text.write("[\{group_row("8", "0")},\{group_row("8", "1")}]")
    },
    (client, requests) => {
      expect_group_failure(
        () => ignore(client.list_groups()),
        reason => reason is InvalidResponse,
        200,
      )
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Z011 pages by offset and never follows Link URLs" {
  with_groups(
    (req, conn) => {
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Total-Results": "3",
        "Link": "</api/not-a-group-page>; rel=\"next\"",
      }
      conn.send_response(200, "OK", extra_headers=headers)
      match req.path {
        "/api/users/0/groups?start=0&limit=2" =>
          conn.text.write("[\{group_row("4", "0")},\{group_row("7", "0")}]")
        "/api/users/0/groups?start=2&limit=2" =>
          conn.text.write("[\{group_row("4", "0")}]")
        "/api/users/0/groups?start=4&limit=2"
        | "/api/users/0/groups?start=2147483647&limit=2147483647" =>
          conn.text.write("[]")
        _ => fail("unexpected route")
      }
    },
    (client, requests) => {
      let first = client.list_groups(limit=2)
      assert_eq(first.entries.map(g => g.id.0), [4L, 7L])
      assert_eq(
        (first.total, first.start, first.limit, first.next_start),
        (3, 0, 2, Some(2)),
      )
      assert_eq(requests.length(), 2)
      let last = client.list_groups(start=first.next_start.unwrap(), limit=2)
      assert_eq(
        (last.total, last.start, last.limit, last.next_start),
        (3, 2, 2, None),
      )
      assert_eq(last.entries.map(g => g.id.0), [4L])
      let outside = client.list_groups(start=4, limit=2)
      assert_true(outside.entries.is_empty() && outside.next_start is None)
      let huge = client.list_groups(start=2147483647, limit=2147483647)
      assert_true(huge.entries.is_empty() && huge.next_start is None)
      assert_eq(requests.length(), 5)
    },
  )
}

///|
async test "Z011 requires an ASCII decimal Int32 Total-Results" {
  for
    total in [
      None,
      Some(""),
      Some("-1"),
      Some("+1"),
      Some("1.0"),
      Some("1e0"),
      Some("١"),
      Some("2147483648"),
    ] {
    for body in ["[]", "[\{group_row("8", "0")}]"] {
      with_groups(
        (_, conn) => {
          let h : Map[@http.CaseInsensitiveString, String] = Map([])
          if total is Some(value) {
            h["Total-Results"] = value
          }
          conn.send_response(200, "OK", extra_headers=h)
          conn.text.write(body)
        },
        (client, requests) => {
          expect_group_failure(
            () => ignore(client.list_groups()),
            reason => reason is InvalidResponse,
            200,
          )
          assert_eq(requests.length(), 2)
        },
      )
    }
  }
}

///|
async test "Z011 rejects pages shorter or longer than the advertised slice" {
  let row = group_row("8", "0")
  for
    (total, start, limit, body) in [
      (2, 0, 2, "[\{row}]"),
      (1, 0, 2, "[]"),
      (3, 0, 1, "[\{row},\{group_row("9", "0")}]"),
      (1, 1, 1, "[\{row}]"),
      (0, 2147483647, 2147483647, "[\{row}]"),
    ] {
    with_groups(
      (_, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Total-Results": total.to_string(),
        })
        conn.text.write(body)
      },
      (client, requests) => {
        expect_group_failure(
          () => ignore(client.list_groups(start~, limit~)),
          reason => reason is InvalidResponse,
          200,
        )
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z011 instance mismatch wins over 503 retry and preserves binding" {
  let first_path = "/api/users/0/groups?start=0&limit=1"
  let next_path = "/api/users/0/groups?start=1&limit=1"
  let mut next_attempts = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      if req.path == first_path {
        conn.send_response(200, "OK", extra_headers={ "Total-Results": "2" })
        conn.text.write("[\{group_row("4", "0")}]")
      } else {
        assert_eq(req.path, next_path)
        next_attempts += 1
        if next_attempts == 1 {
          conn.send_response(503, "fixture-private-text", extra_headers={
            "Zotero-Server-ID": "changed-fixture",
            "Retry-After": "0",
          })
        } else {
          conn.send_response(200, "OK", extra_headers={ "Total-Results": "2" })
          conn.text.write("[\{group_row("7", "0")}]")
        }
      }
    },
    (client, requests) => {
      let first = client.list_groups(limit=1)
      let start = first.next_start.unwrap()
      expect_group_failure(
        () => ignore(client.list_groups(start~, limit=1)),
        reason => reason is InstanceChanged,
        503,
      )
      assert_eq(requests.map(r => r.path), ["/api/", first_path, next_path])
      let last = client.list_groups(start~, limit=1)
      assert_eq(last.entries.map(group => (group.id.0, group.server_id.0)), [
        (7L, "groups-fixture"),
      ])
      assert_eq(last.next_start, None)
      assert_eq(requests.map(r => r.path), [
        "/api/", first_path, next_path, next_path,
      ])
    },
  )
}

///|
async test "Z011 retries only the group page after Retry-After zero" {
  let mut attempts = 0
  with_groups(
    (_, conn) => {
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "fixture-private-text", extra_headers={
          "Retry-After": "0",
        })
      } else {
        conn.send_response(200, "OK", extra_headers={ "Total-Results": "0" })
        conn.write(b"[]")
      }
    },
    (client, requests) => {
      assert_true(client.list_groups().entries.is_empty())
      let path = "/api/users/0/groups?start=0&limit=20"
      assert_eq(requests.map(r => r.path), ["/api/", path, path])
      assert_eq(
        requests[2].headers.get("Zotero-Server-ID"),
        Some("groups-fixture"),
      )
    },
  )
}

///|
async test "Z011 maps ordinary status errors without retaining service text" {
  for status in [304, 401, 403, 404, 412, 501] {
    with_groups(
      (_, conn) => {
        conn.send_response(status, "fixture-private-text")
        if status != 304 {
          conn.write(b"fixture-private-body")
        }
      },
      (client, requests) => {
        expect_group_failure(
          () => ignore(client.list_groups()),
          reason => {
            match status {
              304 => reason is InvalidResponse
              401 => reason is AuthRequired
              412 => reason is InstanceChanged
              501 => reason is UnsupportedVersion
              _ => reason is HttpError
            }
          },
          status,
        )
        assert_eq(requests.length(), 2)
      },
    )
  }
}

///|
async test "Z011 leaves root discovery errors unchanged and does not read a page" {
  with_groups(
    (_, _) => fail("looked up a page after discovery failed"),
    (client, requests) => {
      let f = expect_failure(() => ignore(client.list_groups()))
      assert_true(f.reason is ApiDisabled)
      assert_eq(f.operation, "server_info")
      assert_eq(f.http_status, Some(403))
      assert_true(f.item_key is None && f.retry_after_seconds is None)
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    root=403,
  )
}

///|
async test "Z011 maps 412 after an ordinary page retry to InstanceChanged" {
  let mut attempts = 0
  with_groups(
    (_, conn) => {
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "fixture-private-text", extra_headers={
          "Retry-After": "0",
        })
      } else {
        conn.send_response(412, "fixture-private-text")
      }
    },
    (client, requests) => {
      expect_group_failure(
        () => ignore(client.list_groups()),
        reason => reason is InstanceChanged,
        412,
      )
      let path = "/api/users/0/groups?start=0&limit=20"
      assert_eq(requests.map(r => r.path), ["/api/", path, path])
    },
  )
}
