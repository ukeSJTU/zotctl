///|
fn trash_fixture_item(
  key : String,
  kind : String,
  fields : Json,
  library_type~ : String = "group",
  library_id~ : Int32 = 7,
  version~ : Int32 = 7,
) -> Json raise {
  guard fields is Object(data) else { fail("expected object fields") }
  data["itemType"] = Json::string(kind)
  {
    "key": key,
    "version": version,
    "library": { "type": library_type, "id": library_id },
    "data": fields,
  }
}

///|
async fn send_trash_fixture(
  conn : @http.ServerConnection,
  rows : Array[Json],
  total~ : Int32 = rows.length(),
  version~ : String = "10",
  instance~ : String = "groups-fixture",
  link? : String,
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Zotero-Server-ID": instance,
    "Last-Modified-Version": version,
    "Total-Results": total.to_string(),
  }
  if link is Some(value) {
    headers["Link"] = value
  }
  conn.send_response(200, "Synthetic", extra_headers=headers)
  conn.text.write(Json::array(rows).stringify())
}

///|
const GROUP_TRASH = "/api/groups/7/items/trash"

///|
const TRASH_SCAN = "?start=0&limit=100&sort=dateModified&direction=desc"

///|
async test "Items::list_trash reads a directly deleted group item without authorization" {
  let raw = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      check_item_request(req, None)
      assert_eq(conn.read_all(), b"")
      send_trash_fixture(conn, [raw])
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let page = items.list_trash()
      assert_eq(page.total, 1)
      assert_eq(page.entries[0].item.raw, raw)
      assert_true(page.entries[0].source is Direct)
      assert_eq(page.version.0, 10L)
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Items::list_trash top reads only the personal top route" {
  let row = trash_fixture_item(
    "NATE2345",
    "note",
    { "deleted": 1 },
    library_type="user",
    library_id=42,
  )
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/items/trash/top" + TRASH_SCAN)
      check_item_request(req, None)
      send_trash_fixture(conn, [row])
    },
    (client, _) => {
      let page = client.personal_library().items().list_trash(top=true)
      assert_eq(page.personal_user_id(), Some(42L))
      assert_eq(page.entries[0].item.key.0, "NATE2345")
    },
  )
}

///|
async test "Items::list_trash explains an unmarked child attachment by its deleted book" {
  let rows = [
    trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "BAAK2345",
      "linkMode": "imported_file",
      "contentType": "application/pdf",
    }),
    trash_fixture_item("BAAK2345", "book", { "deleted": true }),
  ]
  with_groups((_, conn) => send_trash_fixture(conn, rows), (client, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let page = items.list_trash(all=true)
    let files = page.entries.filter(row => row.item.key.0 == "FILE2345")
    guard files is [{ source: Inherited(ancestor), .. }] else {
      fail("expected inherited attachment")
    }
    assert_eq(ancestor.0, "BAAK2345")
  })
}

///|
async test "Items::list_trash top rejects a directly deleted child instead of promoting it" {
  let row = trash_fixture_item("NATE2345", "note", {
    "parentItem": "BAAK2345",
    "deleted": true,
  })
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + "/top" + TRASH_SCAN)
      send_trash_fixture(conn, [row])
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(
        expect_failure(() => ignore(items.list_trash(top=true))).reason
        is InvalidResponse,
      )
    },
  )
}
