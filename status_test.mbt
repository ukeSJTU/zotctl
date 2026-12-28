///|
test "reject invalid timeouts and non-local or ambiguous endpoints" {
  for
    url in [
      "http://localhost@evil/api/", "http://127.1/api/", "http://127.0.0.1:65536/api/",
      "http://localhost:0/api", "http://localhost/api?a", "http://localhost/api/#",
      "http://127.0.0.256/api/", "https://localhost/api/", "http://[::2]/api/", "http://localhost.evil/api/",
      "http://127.01.0.1/api/",
    ] {
    try @zotctl.Client::new(base_url=url) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("expected invalid settings")
    }
  }
  for ms in [-1, 0] {
    try @zotctl.Client::new(timeout_ms=ms) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("expected invalid settings")
    }
  }
  for
    url in [
      "http://127.0.0.2/api/", "http://[::1]:6000/api", "http://localhost/api",
    ] {
    ignore(@zotctl.Client::new(base_url=url))
  }
}

///|
async test "Z001 complete 403 headers suffice even if body stalls" {
  let server = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let requests = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      let conn = server.accept()
      defer conn.close()
      requests.push(conn.read_until(b"\r\n\r\n"))
      conn.write(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 100\r\n\r\n")
      @async.sleep(3000)
    }
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api/",
      timeout_ms=200,
    )
    try client.server_info() catch {
      @zotctl.ClientError(f) =>
        assert_true(f.reason is ApiDisabled && f.http_status == Some(403))
      e => raise e
    } noraise {
      _ => fail("expected disabled API")
    }
    assert_eq(requests.length(), 1)
  }
}

///|
async test "Z001 direct SDK recovers and pins the first healthy instance" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let paths = []
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        paths.push(req.path)
        assert_true(req.meth is Get)
        assert_true(req.headers.get("Zotero-API-Key") is None)
        if paths.length() == 1 {
          conn.send_response(503, "Busy", extra_headers={ "Retry-After": "0" })
        } else {
          let id = if paths.length() == 3 { "other" } else { "fixture-01" }
          conn.send_response(200, "OK", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "Zotero-Server-ID": id,
          })
          conn.write(b"Local API")
        }
        conn.end_response()
      })
    }
    let client = @zotctl.Client::new(
      base_url="http://\{server.local_addr()}/api",
    )
    assert_true(paths.is_empty())
    let info = client.server_info()
    assert_eq(info.desktop_version, "10.0.11")
    assert_eq(info.api_version, 3)
    assert_eq(info.zotero_schema_version, 44)
    assert_eq(info.server_id.0, "fixture-01")
    try client.server_info() catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InstanceChanged)
      e => raise e
    } noraise {
      _ => fail("unexpected switch")
    }
    assert_eq(client.server_info().server_id.0, "fixture-01")
    assert_eq(paths, ["/api/", "/api/", "/api/", "/api/"])
  }
}
