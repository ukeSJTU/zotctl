///|
let document =
  #|{"version":44,"itemTypes":[{"itemType":"annotation","fields":[],"creatorTypes":[]},{"itemType":"artwork","fields":[{"field":"artworkMedium","baseField":"medium"}],"creatorTypes":[{"creatorType":"artist"}]}],"csl":{"type":"graphic"},"locales":{"zh":"绘画"},"future":{"exact":9007199254740993}}

///|
priv struct ServiceSchema {
  mut id : String
  mut version : String
  mut root : Int32
  mut status : Int32
  mut body : Bytes
  headers : Map[@http.CaseInsensitiveString, String]
  requests : Array[String]
}

///|
async fn with_schema(
  run : async (@zotctl.Client, ServiceSchema) -> Unit,
) -> Unit {
  let s : ServiceSchema = {
    id: "sample",
    version: "44",
    root: 200,
    status: 200,
    body: @utf8.encode(document),
    headers: { "Zotero-Server-ID": "sample", "Zotero-Schema-Version": "44" },
    requests: [],
  }
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  @async.with_task_group() <| group => {
    group.spawn_bg(no_wait=true) <| () => {
      server.run_forever() <| ((req, conn) => {
        assert_true(req.meth is Get)
        s.requests.push(req.path)
        if req.path == "/api/" {
          conn.send_response(s.root, "Root", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": s.version,
            "Zotero-Server-ID": s.id,
          })
        } else {
          assert_eq(req.path, "/api/schema")
          assert_eq(req.headers.get("Zotero-Server-ID"), Some(s.id))
          assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
          for
            name in [
              "If-Modified-Since-Version", "Zotero-API-Key", "Authorization", "Cookie",
            ] {
            assert_true(req.headers.get(name) is None)
          }
          if s.status == 503 && s.headers.get("Retry-After") == Some("0") {
            conn.send_response(503, "Busy", extra_headers=s.headers)
            s.status = 200
            conn.end_response()
            return
          }
          conn.send_response(s.status, "Schema", extra_headers=s.headers)
          if s.status == 200 {
            conn.write(s.body)
          }
        }
        conn.end_response()
      })
    }
    run(@zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"), s)
  }
}

///|
async test "Z002 schema retains the complete service document" {
  with_schema((client, s) => {
    let info = client.schema()
    assert_eq(info.server_id.0, "sample")
    assert_eq(info.zotero_schema_version, 44)
    assert_eq(info.raw.stringify(), document)
    assert_eq(s.requests, ["/api/", "/api/schema"])
  })
}

///|
async test "Z002 schema cache follows discovery and isolates mutable trees" {
  with_schema((client, s) => {
    for _ in 0..<2 {
      let raw = client.schema().raw
      assert_eq(raw.stringify(), document)
      guard raw is { "future": Object(fields), "itemTypes": Array(types), .. } else {
        fail("shape")
      }
      fields.clear()
      types.clear()
    }
    assert_eq(client.schema().raw.stringify(), document)
    assert_eq(s.requests, ["/api/", "/api/schema", "/api/", "/api/"])
    s.version = "45"
    s.headers["Zotero-Schema-Version"] = "45"
    let newer = document.replace(old=":44", new=":45")
    s.body = @utf8.encode(newer)
    assert_eq(client.schema().raw.stringify(), newer)
    s.root = 403
    try client.schema() catch {
      @zotctl.ClientError(f) => assert_eq(f.operation, "server_info")
      e => raise e
    } noraise {
      _ => fail("used old cache")
    }
    s.root = 200
    s.id = "changed"
    try client.schema() catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InstanceChanged)
      e => raise e
    } noraise {
      _ => fail("changed instance")
    }
    assert_eq(s.requests.length(), 8)
    with_schema((other, r) => {
      r.id = "another"
      r.version = "45"
      r.headers["Zotero-Schema-Version"] = "45"
      let alternate = newer.replace(old="绘画", new="Gemälde")
      r.body = @utf8.encode(alternate)
      r.headers["Zotero-Server-ID"] = r.id
      let result = other.schema()
      assert_eq(result.server_id.0, r.id)
      assert_eq(result.raw.stringify(), alternate)
      assert_eq(r.requests.length(), 2)
    })
  })
}

///|
async fn invalid_schema(client : @zotctl.Client) -> Unit {
  try client.schema() catch {
    @zotctl.ClientError(f) => {
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.operation, "schema")
      assert_eq(f.http_status, Some(200))
    }
    e => raise e
  } noraise {
    _ => fail("accepted invalid schema")
  }
}

///|
async test "Z002 malformed documents and inconsistent identity never enter cache" {
  with_schema((client, s) => {
    for
      body in [
        b"\xff",
        b"{}",
        b"[]",
        @utf8.encode(document + "{}"),
        @utf8.encode(document.replace(old=":44", new=":44,\"version\":44")),
      ] {
      s.body = body
      invalid_schema(client)
    }
    for
      (old, new) in [
        (":44", ":43"),
        (":44", ":44.0"),
        ("annotation", " "),
        ("artwork", "annotation"),
        ("\"fields\":[]", "\"fields\":{}"),
        ("\"creatorTypes\":[]", "\"roles\":[]"),
        ("\"itemTypes\"", "\"unknown\""),
      ] {
      s.body = @utf8.encode(document.replace(old~, new~))
      invalid_schema(client)
    }
    s.body = b"{\"version\":44,\"itemTypes\":[]}"
    invalid_schema(client)
    s.body = @utf8.encode(document)
    for header in ["Zotero-Server-ID", "Zotero-Schema-Version"] {
      let name : @http.CaseInsensitiveString = header
      let original = s.headers[name]
      s.headers.remove(name)
      invalid_schema(client)
      s.headers[name] = ""
      invalid_schema(client)
      s.headers[name] = original
    }
    s.headers["Zotero-Schema-Version"] = "45"
    invalid_schema(client)
    s.headers["Zotero-Schema-Version"] = "44"
    assert_eq(client.schema().raw.stringify(), document)
  })
}

///|
async test "Z002 schema distinguishes HTTP failures from instance conflicts and retries" {
  with_schema((client, s) => {
    s.headers.clear()
    for code in [401, 501, 412, 403, 404, 302, 201, 304] {
      s.status = code
      try client.schema() catch {
        @zotctl.ClientError(f) => {
          assert_eq(f.operation, "schema")
          assert_true(
            match code {
              401 => f.reason is AuthRequired
              501 => f.reason is UnsupportedVersion
              412 => f.reason is InstanceChanged
              201 | 304 => f.reason is InvalidResponse
              _ => f.reason is HttpError
            },
          )
          assert_eq(f.http_status, Some(code))
        }
        e => raise e
      } noraise {
        _ => fail("bad status")
      }
    }
    s.headers["Zotero-Server-ID"] = "changed"
    s.headers["Retry-After"] = "60"
    for code in [401, 503, 200] {
      s.status = code
      s.body = b"invalid"
      try client.schema() catch {
        @zotctl.ClientError(f) => {
          assert_true(f.reason is InstanceChanged)
          assert_eq(f.http_status, Some(code))
          assert_true(f.retry_after_seconds is None)
        }
        e => raise e
      } noraise {
        _ => fail("alien instance")
      }
    }
    s.headers["Zotero-Server-ID"] = s.id
    s.status = 503
    try client.schema() catch {
      @zotctl.ClientError(f) => {
        assert_true(f.reason is HttpError)
        assert_eq(f.retry_after_seconds, Some(60N))
      }
      e => raise e
    } noraise {
      _ => fail("long delay")
    }
    assert_eq(s.requests.length(), 24)
  })
}

///|
async test "Z002 retries a transient schema read without rediscovery" {
  with_schema((client, s) => {
    s.status = 503
    s.headers["Retry-After"] = "0"
    assert_eq(client.schema().raw.stringify(), document)
    assert_eq(s.requests, ["/api/", "/api/schema", "/api/schema"])
  })
}
