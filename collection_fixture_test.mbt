///|
fn collection_row(
  key : String,
  name : String,
  parent~ : Json = Json::boolean(false),
  kind~ : String = "user",
  id~ : Int32 = 47,
  version~ : Int32 = 8,
) -> Json {
  {
    "key": key,
    "version": version,
    "library": { "type": kind, "id": id },
    "data": { "name": name, "parentCollection": parent },
  }
}

///|
async fn send_collection_fixture(
  conn : @http.ServerConnection,
  rows : Array[Json],
  version~ : String = "10",
  total~ : Int32 = rows.length(),
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": "groups-fixture",
    "Last-Modified-Version": version,
    "Total-Results": total.to_string(),
  })
  conn.text.write(Json::array(rows).stringify())
}

///|
fn collection_member(
  key : String,
  data : Json,
  kind~ : String = "user",
  id~ : Int32 = 47,
) -> Json {
  {
    "key": key,
    "version": 9,
    "library": { "type": kind, "id": id },
    "data": data,
  }
}

///|
async fn send_collection_detail(
  conn : @http.ServerConnection,
  row : Json,
  version~ : String = "8",
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": "groups-fixture",
    "Last-Modified-Version": version,
  })
  conn.text.write(row.stringify())
}
