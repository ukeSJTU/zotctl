///|
async fn with_collection_delete_fixture(
  respond : async (@http.RequestHeader, @http.ServerConnection, String) -> Unit,
  run : async (@zotctl.Client, Array[@http.RequestHeader], String) -> Unit,
  padded_port~ : Bool = false,
) -> Unit {
  let server = listen_loopback_http()
  let addr = server.local_addr()
  let authority = if padded_port {
    "127.0.0.1:0\{addr.port}"
  } else {
    addr.to_string()
  }
  let requests = []
  let fixture_id = "collection-delete-\{server.local_addr()}"
  @async.with_task_group(tasks => {
    tasks.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        requests.push(req)
        if req.path == "/api/" {
          conn.send_response(200, "OK", extra_headers={
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "Zotero-Server-ID": fixture_id,
          })
        } else {
          respond(req, conn, fixture_id)
        }
      })
    })
    run(
      @zotctl.Client::new(base_url="http://\{authority}/api/"),
      requests,
      fixture_id,
    )
  })
}

///|
async fn send_delete_page(
  conn : @http.ServerConnection,
  fixture_id : String,
  rows : Array[Json],
  version~ : String = "10",
  total~ : Int32 = rows.length(),
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": fixture_id,
    "Last-Modified-Version": version,
    "Total-Results": total.to_string(),
  })
  conn.text.write(Json::array(rows).stringify())
}

///|
async fn send_delete_detail(
  conn : @http.ServerConnection,
  fixture_id : String,
  row : Json,
  version~ : String = "8",
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": fixture_id,
    "Last-Modified-Version": version,
  })
  conn.text.write(row.stringify())
}

///|
async fn send_delete_grant(
  conn : @http.ServerConnection,
  fixture_id : String,
) -> Unit {
  ignore(conn.read_all())
  conn.send_response(200, "OK", extra_headers={ "Zotero-Server-ID": fixture_id })
  conn.text.write("{\"key\":\"FixtureCollectionGrant123\",\"remember\":false}")
}
