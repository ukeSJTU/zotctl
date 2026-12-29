///|
async fn send_collection_write_grant(conn : @http.ServerConnection) -> Unit {
  ignore(conn.read_all())
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": "groups-fixture",
  })
  conn.text.write("{\"key\":\"FixtureCollectionGrant123\",\"remember\":false}")
}

///|
async fn send_collection_write_receipt(
  conn : @http.ServerConnection,
  body : Json,
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": "groups-fixture",
    "Last-Modified-Version": "11",
  })
  conn.text.write(body.stringify())
}
