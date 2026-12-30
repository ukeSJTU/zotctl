///|
async fn fixture(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
) -> Unit {
  assert_true(req.meth is Get)
  for
    header in [
      "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
    ] {
    assert_true(req.headers.get(header) is None)
  }
  let headers : @http.Headers = {
    "Zotero-Server-ID": "library-check-example",
    "Zotero-Schema-Version": "44",
  }
  let body = match req.path {
    "/api/" => {
      headers["X-Zotero-Version"] = "10.0.11"
      headers["Zotero-API-Version"] = "3"
      ""
    }
    "/api/schema" => {
      let schema =
        #|{"version":44,"itemTypes":[{"itemType":"book","fields":[{"field":"DOI"}],"creatorTypes":[]}]}
      schema
    }
    "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc" => {
      headers["Total-Results"] = "3"
      headers["Last-Modified-Version"] = "9"
      let rows =
        #|[
        #|  {"key":"ATTA2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"attachment","parentItem":"BBBB2345","linkMode":"imported_file"}},
        #|  {"key":"BBBB2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"book","title":"Example","date":"2024","creators":[{"creatorType":"author","name":"Lee"}],"DOI":"10.42/example"}},
        #|  {"key":"AAAA2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"book","title":"Example","date":"2024","creators":[{"creatorType":"author","name":"Lee"}]}}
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
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  defer server.close()
  @async.with_timeout(5000, () => {
    @async.with_task_group(tasks => {
      tasks.spawn_bg(no_wait=true, () => server.run_forever(fixture))
      let client = @sdk.Client::new(
        base_url="http://\{server.local_addr()}/api/",
      )
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let report = @duplicates.check_library_rules(library, item_type="book")
      assert_eq(report.version.0, 9L)
      assert_eq(report.entries.map(entry => entry.key.0), [
        "AAAA2345", "BBBB2345",
      ])
      assert_true(
        report.entries[0].reasons is [Duplicates, MissingDoi, MissingAttachment],
      )
      assert_true(
        report.entries[0].partners is [{ kind: MetadataCandidate, .. }],
      )
      println(
        "Synthetic group: AAAA2345 is a duplicate candidate and has no DOI or file attachment record",
      )
    })
  })
}
