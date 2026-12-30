///|
async fn fixture(
  request : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  assert_true(request.meth is Get)
  for
    header in [
      "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
    ] {
    assert_true(request.headers.get(header) is None)
  }
  let headers : @http.Headers = { "Zotero-Server-ID": "duplicates-example" }
  let body = match request.path {
    "/api/" => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      headers["Zotero-Schema-Version"] = "44"
      ""
    }
    "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc" => {
      assert_eq(
        request.headers.get("Zotero-Server-ID"),
        Some("duplicates-example"),
      )
      headers["Total-Results"] = "2"
      headers["Last-Modified-Version"] = "9"
      let rows =
        #|[
        #|  {"key":"BBBB2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"book","DOI":"10.42/example"}},
        #|  {"key":"AAAA2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"journalArticle","DOI":"https://doi.org/10.42/EXAMPLE"}}
        #|]
      rows
    }
    _ => fail("unexpected example request")
  }
  conn.send_response(200, "Fixture", extra_headers=headers)
  conn.text.write(body)
  conn.end_response()
}

///|
fn main {
  let left = @duplicates.MatchInput::new(
    title="Field Notes",
    first_author="Lee",
    date="May 2024",
    doi="10.42/notes",
  )
  let right = @duplicates.MatchInput::new(
    title="field notes",
    first_author="Lee",
    date="2024",
  )
  let pairs = @duplicates.find_matches([left, right])
  assert_true(pairs is [{ first: 0, second: 1, kind: MetadataCandidate, }])
  println("Pure match: positions 0 and 1 are a metadata candidate")

  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => server.run_forever(fixture))
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let report = @duplicates.check_library(library)
      assert_eq(report.entries.map(entry => entry.key.0), [
        "AAAA2345", "BBBB2345",
      ])
      assert_true(report.entries[0].partners is [{ kind: ExactDoi, .. }])
      println(
        "Synthetic group: \{report.entries.length()} affected keys at version \{report.version.0}",
      )
    })
  })
}
