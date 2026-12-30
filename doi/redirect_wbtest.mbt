///|
async fn redirect_response(
  conn : @http.ServerConnection,
  location : String,
  status~ : Int32 = 302,
) -> Unit {
  conn.send_response(status, "Redirect", extra_headers={
    "Location": location,
    "Set-Cookie": "private=do-not-forward",
  })
  conn.end_response()
}

///|
async test "Resolver follows both official agency templates and reports final trusted host" {
  for
    fixture in [
      (
        "10.1126/science.1157784", "https://api.crossref.org/v1/works/10.1126/science.1157784/transform",
        "api.crossref.org", "/v1/works/10.1126/science.1157784/transform",
      ),
      (
        "10.5284/1015681", "https://data.crosscite.org/10.5284/1015681", "data.crosscite.org",
        "/10.5284/1015681",
      ),
      (
        "10.42/a,b%+#?é/x", "HTTPS://API.CROSSREF.ORG:443/v1/works/10.42%2Fa%2Cb%25%2B%23%3F%C3%A9%2Fx/transform",
        "api.crossref.org", "/v1/works/10.42/a%2Cb%25%2B%23%3F%C3%A9%2Fx/transform",
      ),
    ] {
    let (doi, location, host, path) = fixture
    let paths : Array[String] = []
    with_doi_server(
      (request, conn) => {
        paths.push(request.path)
        assert_eq(request.headers.get("Cookie"), None)
        assert_eq(request.headers.get("Authorization"), None)
        assert_eq(request.headers.get("Accept"), Some(CSL_MEDIA_TYPE))
        if paths.length() == 1 {
          redirect_response(conn, location)
        } else {
          serve_csl(conn, "{\"type\":\"book\",\"title\":\"result\"}")
        }
      },
      (resolver, services) => {
        guard resolver.resolve(doi).outcome is Resolved({ source, .. }) else {
          fail("trusted target was not followed")
        }
        assert_eq(source.host(), host)
        assert_eq(services, ["https://doi.org", "https://\{host}"])
        assert_eq(paths[1], path)
      },
    )
  }
}

///|
async test "Resolver rejects untrusted redirect routes and never dispatches the next request" {
  for
    raw in [
      "", "/10.42/example", "//data.crosscite.org/10.42/example", "http://data.crosscite.org/10.42/example",
      "https://data.crosscite.org:444/10.42/example", "https://SECRET@data.crosscite.org/10.42/example",
      "https://127.0.0.1/10.42/example", "https://[::1]/10.42/example", "https://data.crosscite.org/10.42/example?token=SECRET",
      "https://data.crosscite.org/10.42/example#SECRET", "https://data.crosscite.org/10.42/other",
      "https://data.crosscite.org/10.42/%2565xample", "https://data.crosscite.org/10.42/%65xampl%",
      "https://data.crosscite.org/10.42/%FF", "https://data.crosscite.org/%20%2010.42/example",
      "https://data.crosscite.org/doi:10.42/example", "https://data.crosscite.org/https:%2F%2Fdoi.org%2F10.42%2Fexample",
      "https://data.crosscite.org/10.42/../example", "https://data.crosscite.org/10.42/%2E/example",
      "https://data.crosscite.org/10.42/..%2Fexample", "https://data.crosscite.org/10.42/example%5c",
      "https://data.crosscite.org/10.42/exa mple", "https://data.crosscite.org/10.42/example,",
      "https://api.crossref.org/v2/works/10.42/example/transform", "https://api.crossref.org/v1/works/10.42/example",
      "https://api.crossref.org/v1/works/10.42/other/transform",
    ] {
    with_doi_server((_, conn) => redirect_response(conn, raw), (
      resolver,
      services,
    ) => {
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
    })
  }
  for
    raw in [
      "https://data.crosscite.org.example.com/10.42/example", "https://publisher.example/10.42/example",
    ] {
    with_doi_server((_, conn) => redirect_response(conn, raw), (
      resolver,
      services,
    ) => {
      assert_true(
        resolver.resolve("10.42/example").outcome
        is Failed({ reason: UnsupportedService, source: Some(DoiOrg), .. }),
      )
      assert_eq(services, ["https://doi.org"])
    })
  }
}

///|
async test "Resolver accepts only specified redirect statuses and rejects agency loops" {
  let crossref = "https://api.crossref.org/v1/works/10.42/example/transform"
  let datacite = "https://data.crosscite.org/10.42/example"
  for status in [301, 302, 303, 307, 308, 300, 304, 305, 306] {
    let calls = Ref(0)
    with_doi_server(
      (_, conn) => {
        calls.val += 1
        match calls.val {
          1 => redirect_response(conn, crossref, status~)
          2 => redirect_response(conn, datacite)
          _ => redirect_response(conn, crossref)
        }
      },
      (resolver, services) => {
        let outcome = resolver.resolve("10.42/example").outcome
        if status is (301 | 302 | 303 | 307 | 308) {
          assert_true(
            outcome
            is Failed(
              {
                reason: RedirectLoop,
                source: Some(DataCite),
                http_status: Some(302),
                ..
              },
            ),
          )
          assert_eq(services, [
            "https://doi.org", "https://api.crossref.org", "https://data.crosscite.org",
          ])
        } else {
          assert_true(
            outcome
            is Failed(
              {
                reason: HttpStatus,
                source: Some(DoiOrg),
                http_status: Some(code),
                ..
              },
            ) &&
            code == status,
          )
          assert_eq(services, ["https://doi.org"])
        }
      },
    )
  }
}
