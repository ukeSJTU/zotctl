///|
async fn auth_server(
  run : async (@zotctl.Client, Array[String]) -> Unit,
  status~ : Int32 = 200,
  body~ : Bytes = b"{\"key\":\"SyntheticOnly123\",\"remember\":true}",
  id~ : String = "same",
  before? : async (String, Bytes, @http.ServerConnection) -> Bool,
  root~ : Int32 = 200,
  retry~ : String = "17",
  server? : @http.Server,
) -> Unit {
  let owns_server = server is None
  let server = match server {
    Some(server) => server
    None => listen_loopback_http()
  }
  defer (if owns_server { server.close() })
  let paths = []
  let instance = "auth-\{server.local_addr().port}"
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        paths.push(req.path)
        let forbidden : Array[@http.CaseInsensitiveString] = [
          "Authorization", "Cookie", "Zotero-API-Key", "Zotero-Write-Token",
        ]
        for field in forbidden {
          assert_true(req.headers.get(field) is None)
        }
        if req.path == "/api/" {
          assert_true(req.meth is Get)
          conn.send_response(root, "Root", extra_headers={
            "Zotero-Server-ID": instance,
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "X-Zotero-Version": "10.0.11",
          })
        } else {
          assert_true(req.meth is Post)
          assert_eq(req.path, "/api/local/authorize")
          assert_eq(req.headers.get("Zotero-Server-ID"), Some(instance))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          let request = conn.read_all()
          assert_eq(
            req.headers.get("Content-Length"),
            Some(request.length().to_string()),
          )
          if before is Some(hook) &&
            hook("http://\{server.local_addr()}/api/", request, conn) {
            return
          }
          let h : Map[@http.CaseInsensitiveString, String] = {
            "Retry-After": retry,
            "Location": "/api/",
          }
          if id != "" {
            h["Zotero-Server-ID"] = if id == "same" { instance } else { id }
          }
          conn.send_response(status, "Response", extra_headers=h)
          conn.write(body)
        }
        conn.end_response()
      })
    }
    run(
      @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
      paths,
    )
  }
}

///|
async test "Z008 authorization binds an explicit app name without credentials" {
  auth_server(
    (client, paths) => {
      let grant = client.authorize(" 文献 \"Tool\" ")
      assert_false(grant.remember)
      assert_eq(grant.server_id.0, client.server_info().server_id.0)
      assert_eq(paths, ["/api/", "/api/local/authorize", "/api/"])
    },
    body=b"{\"key\":\"SyntheticOnly123\",\"remember\":false}",
    before=(_, body, _) => {
      let expected : Json = { "appName": "文献 \"Tool\"" }
      assert_eq(@json.parse(@utf8.decode(body)), expected)
      false
    },
  )
}

///|
async test "Z008 reusable permission on an already bound client" {
  auth_server((client, paths) => {
    ignore(client.server_info())
    let grant = client.authorize("Test")
    assert_true(grant.remember)
    assert_eq(paths, ["/api/", "/api/local/authorize"])
  })
}

///|
async fn auth_failure(
  client : @zotctl.Client,
  name~ : String = "Test",
) -> @zotctl.Failure {
  try client.authorize(name) catch {
    @zotctl.ClientError(f) => f
    e => raise e
  } noraise {
    _ => fail("expected authorization failure")
  }
}

///|
async test "Z008 validate name before discovery and preserve root failures" {
  auth_server(
    (client, paths) => {
      for name in ["", " \t\r\n", "\u00a0\u3000"] {
        let f = auth_failure(client, name~)
        assert_true(f.reason is InputError)
        assert_eq(f.operation, "authorize")
        assert_eq(f.http_status, None)
      }
      assert_eq(paths, [])
      let f = auth_failure(client)
      assert_true(f.reason is ApiDisabled)
      assert_eq(f.http_status, Some(403))
      assert_eq(f.operation, "server_info")
      assert_eq(paths, ["/api/"])
    },
    root=403,
  )
}

///|
async test "Z008 never accept malformed or unbound credentials" {
  for
    body in [
      b"\xff", b"[]", b"{}", b"{\"key\":\"a\",\"remember\":1}", b"{\"key\":\"a\",\"key\":\"b\",\"remember\":false}",
      b"{\"key\":\"\",\"remember\":true}", b"{\"key\":\"private\\nvalue\",\"remember\":true}",
      b"{\"key\":\"private\",\"remember\":true,\"denied\":true}", b"{\"key\":\"private\",\"remember\":true}{}",
    ] {
    auth_server(
      (client, paths) => {
        let f = auth_failure(client)
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.operation, "authorize")
        assert_eq(f.http_status, Some(200))
        assert_eq(paths.length(), 2)
      },
      body~,
    )
  }
  auth_server(
    (client, _) => assert_true(auth_failure(client).reason is InvalidResponse),
    id="",
  )
}

///|
async test "Z008 instance mismatch overrides success, denial and throttling" {
  for status in [200, 403, 429, 503, 412] {
    auth_server(
      (client, paths) => {
        let f = auth_failure(client)
        assert_true(f.reason is InstanceChanged)
        assert_eq(f.http_status, Some(status))
        assert_eq(f.retry_after_seconds, None)
        ignore(client.server_info())
        assert_eq(paths.length(), 3)
      },
      status~,
      retry="60",
      id=if status == 412 { "same" } else { "changed" },
    )
  }
}

///|
async test "Z008 only an unambiguous rejection is AuthDenied" {
  for
    (body, denied) in [
      (b"{\"denied\":true}", true),
      (b"\xff", false),
      (b"{}", false),
      (b"{\"denied\":false,\"denied\":true}", false),
      (b"{\"denied\":true,\"key\":\"secret\"}", false),
      (b"{\"denied\":true,\"remember\":false}", false),
    ] {
    auth_server(
      (client, paths) => {
        let f = auth_failure(client)
        assert_true(
          if denied {
            f.reason is AuthDenied
          } else {
            f.reason is HttpError
          },
        )
        assert_eq(f.http_status, Some(403))
        assert_eq(paths.length(), 2)
      },
      status=403,
      body~,
    )
  }
}

///|
async test "Z008 HTTP errors retain throttling without resubmitting or redirecting" {
  for status in [429, 401, 501, 307, 500, 502, 503, 504, 428] {
    auth_server(
      (client, paths) => {
        let f = auth_failure(client)
        assert_true(
          match status {
            401 => f.reason is AuthRequired
            501 => f.reason is UnsupportedVersion
            _ => f.reason is HttpError
          },
        )
        assert_eq(f.http_status, Some(status))
        assert_eq(
          f.retry_after_seconds,
          if status is (429 | 502 | 503 | 504) {
            Some(17N)
          } else {
            None
          },
        )
        assert_eq(paths, ["/api/", "/api/local/authorize"])
      },
      status~,
    )
  }
}

///|
async test "Z008 public clients serialize prompts for one loopback instance" {
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let mut url = ""
  let prompts = []
  let server = listen_loopback_http()
  defer server.close()
  @async.with_timeout(3000, () => {
    auth_server(
      (first, paths) => {
        @async.with_task_group() <| group => {
          let a = group.spawn(() => first.authorize("First"))
          entered.acquire()
          let second = @zotctl.Client::new(base_url=url)
          ignore(second.server_info())
          let b = group.spawn(() => second.authorize("Second"))
          @async.pause()
          // A fresh GET can finish while the first POST is held open.
          ignore(second.server_info())
          assert_eq(prompts, ["First"])
          release.release()
          assert_eq(a.wait().server_id.0, b.wait().server_id.0)
          assert_eq(prompts, ["First", "Second"])
          assert_eq(paths.length(), 5)
        }
      },
      before=(base, body, _) => {
        guard @json.parse(@utf8.decode(body)) is { "appName": String(app), .. } else {
          fail("name")
        }
        prompts.push(app)
        if app == "First" {
          url = base
          entered.release()
          release.acquire()
        }
        false
      },
      server~,
    )
  })
}

///|
async test "Z008 broken response body retains the received status" {
  auth_server(
    (client, paths) => {
      let f = auth_failure(client)
      assert_true(f.reason is Connection)
      assert_eq(f.http_status, Some(200))
      assert_eq(paths.length(), 2)
    },
    before=(_, _, conn) => {
      conn.send_response(200, "OK", extra_headers={ "Content-Length": "128" })
      conn.write(b"{")
      conn.flush_partial_data()
      conn.close()
      true
    },
  )
}
