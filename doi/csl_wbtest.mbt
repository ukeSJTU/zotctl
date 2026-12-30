///|
async fn with_doi_server(
  handler : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (Resolver, Array[String]) -> Unit,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  let services : Array[String] = []
  let resolver = {
    ..Resolver::new(),
    open: uri => {
      services.push(uri)
      @http.ClientConnection("http://\{server.local_addr()}")
    },
  }
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, conn) => handler(request, conn))
    })
    run(resolver, services)
  })
}

///|
async fn serve_csl(
  conn : @http.ServerConnection,
  body : String,
  media~ : String = CSL_MEDIA_TYPE,
) -> Unit {
  conn.send_response(200, "OK", extra_headers={ "Content-Type": media })
  conn.write(@utf8.encode(body))
  conn.end_response()
}

///|
async test "Resolver accepts one CSL object with id and type but no title" {
  let body =
    #|{"id":"record-1","type":"article-journal","unknown":[{"a":1}]}
  with_doi_server((_, conn) => serve_csl(conn, body), (resolver, _) => {
    let result = resolver.resolve("https://doi.org/10.42/Example")
    assert_eq(result.normalized_doi, Some("10.42/example"))
    guard result.outcome is Resolved({ source: DoiOrg, csl, }) else {
      fail("expected a CSL record from doi.org")
    }
    assert_eq(csl, {
      "id": "record-1",
      "type": "article-journal",
      "unknown": [{ "a": 1 }],
    })
  })
}

///|
async test "Resolver requires an allowed CSL media type and accepts parameters" {
  let body =
    #|{"title":"Recorded title","type":"future-csl-type"}
  for
    pair in [
      (CSL_MEDIA_TYPE, true),
      ("Application/CSL+JSON; Charset=UTF-8", true),
      ("application/json; charset=utf-8", true),
      ("text/html", false),
      ("application/json, application/json", false),
      ("application/vnd.other+json", false),
      ("", false),
    ] {
    let (media, accepted) = pair
    with_doi_server((_, conn) => serve_csl(conn, body, media~), (resolver, _) => {
      let result = resolver.resolve("10.42/example")
      if accepted {
        assert_true(result.outcome is Resolved(_))
      } else {
        assert_true(
          result.outcome
          is Failed({ reason: InvalidMediaType, http_status: Some(200), .. }),
        )
      }
    })
  }
}

///|
async test "Resolver rejects empty records and error envelopes instead of treating them as CSL" {
  let inputs = [
    "{}", "{\"title\":\"without type\"}", "{\"type\":\"book\"}", "{\"type\":\"  \",\"title\":\"not enough\"}",
    "{\"type\":\"book\",\"id\":1.25}", "{\"type\":\" ErRoR \" ,\"title\":\"private\"}",
    "{\"type\":\"eRrOrS\",\"id\":\"private\"}", "{\"type\":\" PROBLEM \",\"title\":\"private\"}",
    "{\"type\":\"FAILURE\",\"title\":\"private\"}",
  ]
  for body in inputs {
    with_doi_server((_, conn) => serve_csl(conn, body), (resolver, _) => {
      assert_true(
        resolver.resolve("10.42/example").outcome
        is Failed({ reason: InvalidCsl, .. }),
      )
    })
  }
  for key in ["error", "errors", "message", "message-type"] {
    let body =
      $|{"type":"book","id":123,"\{key}":null}
    with_doi_server((_, conn) => serve_csl(conn, body), (resolver, _) => {
      assert_true(
        resolver.resolve("10.42/example").outcome
        is Failed({ reason: InvalidCsl, .. }),
      )
    })
  }
  let integer =
    #|{"type":"book","id":9007199254740993}
  with_doi_server((_, conn) => serve_csl(conn, integer), (resolver, _) => {
    guard resolver.resolve("10.42/example").outcome is Resolved({ csl, .. }) else {
      fail("integer id rejected")
    }
    assert_true(csl is { "id": Number(_, repr=Some("9007199254740993")), .. })
  })
}

///|
async test "Resolver already rejects malformed UTF-8 malformed JSON arrays and nested duplicate keys" {
  let invalid = [
    b"{\"type\":\"book\",\"title\":\"\xff\"}", b"{\"type\":\"book\",\"title\":\"title\",}",
    b"[{\"type\":\"book\",\"title\":\"title\"}]", b"{\"type\":\"book\",\"id\":\"x\",\"a\":{\"x\":1,\"x\":2}}",
    b"<html>PRIVATE</html>", b"",
  ]
  for body in invalid {
    with_doi_server(
      (_, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": CSL_MEDIA_TYPE,
        })
        conn.write(body)
        conn.end_response()
      },
      (resolver, _) => {
        assert_true(
          resolver.resolve("10.42/example").outcome
          is Failed({ reason: InvalidCsl, http_status: Some(200), .. }),
        )
      },
    )
  }
}

///|
async test "Resolver separates invalid returned DOI and conflicts before missing-title review" {
  for incorrect in ["null", "30", "\"\"", "\"not a DOI\""] {
    let body =
      $|{"type":"book","DOI":\{incorrect}}
    with_doi_server((_, conn) => serve_csl(conn, body), (resolver, _) => {
      assert_true(
        resolver.resolve("10.42/example").outcome
        is Failed({ reason: InvalidRecordDoi, http_status: Some(200), .. }),
      )
    })
  }
  let other =
    #|{"type":"book","DOI":"10.42/other"}
  with_doi_server((_, conn) => serve_csl(conn, other), (resolver, _) => {
    assert_true(
      resolver.resolve("10.42/example").outcome
      is Failed({ reason: DoiConflict, http_status: Some(200), .. }),
    )
  })
  let same =
    #|{"type":"book","DOI":"https://doi.org/10.42/ExAmPlE"}
  with_doi_server((_, conn) => serve_csl(conn, same), (resolver, _) => {
    assert_true(resolver.resolve("10.42/example").outcome is Resolved(_))
  })
}

///|
async test "DOI transport caps streamed CSL at four MiB including the boundary" {
  let body = b"{\"type\":\"book\",\"title\":\"bounded\"}"
  let limit = 4 * 1024 * 1024
  for extra in [0, 1] {
    with_doi_server(
      (_, conn) => {
        conn.send_response(200, "OK", extra_headers={
          "Content-Type": CSL_MEDIA_TYPE,
        })
        conn.write(body)
        conn.write(Bytes::make(limit - body.length() + extra, b' '))
        conn.end_response()
      },
      (resolver, _) => {
        let outcome = resolver.resolve("10.42/example").outcome
        if extra == 0 {
          assert_true(outcome is Resolved(_))
        } else {
          assert_true(
            outcome
            is Failed({ reason: BodyTooLarge, http_status: Some(200), .. }),
          )
        }
      },
    )
  }
}
