///|
async test "DOI transport sends one HTTPS-selected GET with only CSL negotiation" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let resolver = {
    ..Resolver::new(),
    open: uri => {
      assert_eq(uri, "https://doi.org")
      @http.ClientConnection("http://\{server.local_addr()}")
    },
  }
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, conn) => {
        assert_true(request.meth is Get)
        assert_eq(request.path, "/10.42/%2E%2E%2F%2F%C3%A9%23%3F%25%2B")
        assert_eq(
          request.headers.get("Accept"),
          Some("application/vnd.citationstyles.csl+json"),
        )
        for
          header in [
            "Cookie", "Authorization", "Proxy-Authorization", "Zotero-API-Key", "Referer",
          ] {
          assert_eq(
            request.headers.get(@http.CaseInsensitiveString(header)),
            None,
          )
        }
        conn.send_response(404, "missing")
        conn.end_response()
      })
    })
    let result = resolver.resolve("DOI: 10.42/..//é#?%+")
    assert_eq(result.normalized_doi, Some("10.42/..//é#?%+"))
    assert_true(
      result.outcome
      is Failed(
        { reason: HttpStatus, source: Some(DoiOrg), http_status: Some(404), .. },
      ),
    )
  })
}

///|
async fn with_wire_doi_server(
  handler : async (@socket.Tcp) -> Unit,
  run : async (Resolver, Array[String]) -> Unit,
) -> Unit {
  let listener = @socket.TcpServer(@socket.Addr::parse("127.0.0.1:0"))
  defer listener.close()
  let services : Array[String] = []
  let resolver = {
    ..Resolver::new(),
    open: uri => {
      services.push(uri)
      @http.ClientConnection("http://\{listener.local_addr()}")
    },
  }
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      listener.run_forever(conn => {
        defer conn.close()
        ignore(conn.read_until(b"\r\n\r\n"))
        handler(conn)
      })
    })
    run(resolver, services)
  })
}

///|
async test "DOI transport rejects two Location lines combined by the Native client" {
  with_wire_doi_server(
    conn => {
      conn.write(
        b"HTTP/1.1 302 Found\r\nLocation: https://data.crosscite.org/10.42/example\r\nLocation: https://data.crosscite.org/10.42/example\r\nContent-Length: 0\r\n\r\n",
      )
    },
    (resolver, services) => {
      assert_true(
        resolver.resolve("10.42/example").outcome
        is Failed(
          {
            reason: UntrustedRedirect,
            source: Some(DoiOrg),
            http_status: Some(302),
            ..
          },
        ),
      )
      assert_eq(services, ["https://doi.org"])
    },
  )
}

///|
async test "DOI attempt timeout covers body reads and retains a known status" {
  with_wire_doi_server(
    conn => {
      conn.write(
        b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 40\r\n\r\n{",
      )
      assert_true(conn.read() is None)
    },
    (resolver, services) => {
      let waits : Array[Int32] = []
      let resolver = {
        ..resolver,
        timeout_ms: 30,
        wait: millis => {
          waits.push(millis)
          @async.pause()
        },
      }
      let outcome = resolver.resolve("10.42/example").outcome
      assert_true(
        outcome
        is Failed(
          { reason: Timeout, source: Some(DoiOrg), http_status: Some(200), .. },
        ),
      )
      assert_eq(services.length(), 3)
      assert_eq(waits, [500, 1000])
    },
  )
}

///|
async test "Resolver timeouts also cover opening a connection" {
  let opens = Ref(0)
  let waits : Array[Int32] = []
  let resolver = {
    ..Resolver::new(timeout_ms=10),
    open: _ => {
      opens.val += 1
      @async.sleep(1000)
      fail("connection open did not time out")
    },
    wait: millis => {
      waits.push(millis)
      @async.pause()
    },
  }
  let result = resolver.resolve("10.42/example")
  assert_true(
    result.outcome is Failed({ reason: Timeout, http_status: None, .. }),
  )
  assert_eq(opens.val, 3)
  assert_eq(waits, [500, 1000])
}

///|
async test "DOI body limit measures decompressed bytes and closes before the response ends" {
  let buffer = @buffer.Buffer()
  buffer.write_bytesview(b"{\"type\":\"book\",\"title\":\"bounded\"}")
  buffer.write_bytesview(Bytes::make(4_194_305 - buffer.length(), b' '))
  let zipped = @gzip.compress(buffer.to_bytes())
  assert_true(zipped.length() < 4_194_304)
  let closed = @async.Semaphore(1, initial_value=0)
  with_wire_doi_server(
    conn => {
      // Keep eight bytes outstanding even after the compressed stream: the
      // resolver must close without waiting for the rest of the HTTP body.
      let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Encoding: gzip\r\nContent-Length: \{zipped.length() + 8}\r\n\r\n"
      conn.write(@utf8.encode(header))
      conn.write(zipped)
      assert_true(conn.read() is None)
      closed.release()
    },
    (resolver, services) => {
      let outcome = @async.with_timeout(1000, () => {
          resolver.resolve("10.42/example")
        }).outcome
      assert_true(
        outcome is Failed({ reason: BodyTooLarge, http_status: Some(200), .. }),
      )
      @async.with_timeout(1000, () => closed.acquire())
      assert_eq(services.length(), 1)
    },
  )
}

///|
async test "DOI transport does not read or surface status error bodies" {
  let closed = @async.Semaphore(1, initial_value=0)
  with_wire_doi_server(
    conn => {
      conn.write(b"HTTP/1.1 404 PRIVATE\r\nContent-Length: 200\r\n\r\nPRIVATE")
      assert_true(conn.read() is None)
      closed.release()
    },
    (resolver, services) => {
      let result = @async.with_timeout(1000, () => {
        resolver.resolve("10.42/example")
      })
      assert_true(
        result.outcome
        is Failed(
          {
            reason: HttpStatus,
            source: Some(DoiOrg),
            http_status: Some(404),
            retry_after_seconds: None,
          },
        ),
      )
      @async.with_timeout(1000, () => closed.acquire())
      assert_eq(services.length(), 1)
    },
  )
}

///|
async test "DOI transport rejects merged Content-Type values even after parameters" {
  with_wire_doi_server(
    conn => {
      let body = "{\"type\":\"book\",\"title\":\"not unambiguous\"}"
      let reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Type: text/html\r\nContent-Length: \{body.length()}\r\n\r\n\{body}"
      conn.write(@utf8.encode(reply))
    },
    (resolver, _) => {
      assert_true(
        resolver.resolve("10.42/example").outcome
        is Failed({ reason: InvalidMediaType, .. }),
      )
    },
  )
  with_doi_server(
    (_, conn) => {
      serve_csl(
        conn,
        "{\"type\":\"book\",\"title\":\"document\"}",
        media="application/json; profile=\"x,y\"",
      )
    },
    (resolver, _) => {
      assert_true(resolver.resolve("10.42/example").outcome is Resolved(_))
    },
  )
}

///|
async test "Resolver preserves but never sends DOIs whose entire suffix is a URL dot segment" {
  let requests = Ref(0)
  let resolver = {
    ..Resolver::new(),
    open: _ => {
      requests.val += 1
      fail("ambiguous DOI request target")
    },
  }
  let single = resolver.resolve("10.42/.")
  assert_eq(single.normalized_doi, Some("10.42/."))
  assert_true(
    single.outcome
    is Failed({ reason: UnsafeDoiPath, source: None, http_status: None, .. }),
  )
  let batch = resolver.resolve_many(["10.42/..", "doi:10.42/.."])
  assert_eq(batch.map(result => result.normalized_doi), [
    Some("10.42/.."),
    Some("10.42/.."),
  ])
  assert_eq(batch[1].duplicate_of, Some(0))
  assert_true(
    batch
    .iter()
    .all(result => {
      result.outcome
      is Failed({ reason: UnsafeDoiPath, source: None, http_status: None, .. })
    }),
  )
  assert_eq(requests.val, 0)
}
