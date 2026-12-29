///|
async test "Collections::tags preserves same-name types and library counts for both scopes" {
  let root = collection_row("ABCD2345", "Research", kind="group", id=7)
  let manual : Json = {
    "tag": "reading",
    "links": { "self": { "href": "https://invalid.example/never-follow" } },
    "meta": { "type": 0, "numItems": 18 },
  }
  let automatic : Json = {
    "tag": "reading",
    "meta": { "type": 1, "numItems": 5 },
  }
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/groups/7/collections/ABCD2345/items/tags?start=0&limit=20" =>
          send_collection_fixture(conn, [manual, automatic])
        "/api/groups/7/collections/ABCD2345/items/top/tags?start=1&limit=1" =>
          send_collection_fixture(conn, [automatic], total=2)
        _ => fail("unexpected tag scope")
      }
    },
    (client, requests) => {
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      let selector : @zotctl.CollectionSelector = Key(
        @zotctl.CollectionKey::parse("ABCD2345"),
      )
      let page = collections.tags(selector)
      assert_eq(
        page.entries.map(row => (row.tag, row.tag_type, row.num_items)),
        [("reading", 0L, 18L), ("reading", 1L, 5L)],
      )
      assert_eq(page.entries[0].raw, manual)
      let top = collections.tags(selector, top=true, start=1, limit=1)
      assert_eq((top.total, top.next_start, top.version.0), (2, None, 10L))
      assert_eq(requests.length(), 7)
    },
  )
}

///|
async test "Collections::tags discards fallback tags when its anchor vanishes" {
  let root = collection_row("ABCD2345", "Research", kind="group", id=7)
  let mut missing = false
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/groups/7/collections/ABCD2345" if missing =>
          conn.send_response(404, "Missing", extra_headers={
            "Zotero-Server-ID": "groups-fixture",
          })
        "/api/groups/7/collections/ABCD2345" =>
          send_collection_detail(conn, root)
        "/api/groups/7/collections/ABCD2345/items/tags?start=0&limit=20" => {
          missing = true
          send_collection_fixture(conn, [
            { "tag": "Unscoped tag", "meta": { "type": 0, "numItems": 80 } },
          ])
        }
        _ => fail("unexpected range on missing collection")
      }
    },
    (client, requests) => {
      let key = @zotctl.CollectionKey::parse("ABCD2345")
      let collections = client
        .group_library(@zotctl.GroupId::parse("7"))
        .collections()
      assert_true(
        expect_failure(() => ignore(collections.tags(Key(key)))).reason
        is VersionConflict,
      )
      assert_true(
        expect_failure(() => ignore(collections.tags(Key(key), top=true))).reason
        is NotFound,
      )
      assert_eq(requests.length(), 5)
    },
  )
}
