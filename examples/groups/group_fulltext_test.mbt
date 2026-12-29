///|
async test "Z104 Z108 independent Native SDK consumer discovers and continues a group fulltext read" {
  let change_path = "/api/groups/7/fulltext?since=0"
  let item_path = "/api/groups/7/items/FILE2345"
  let text_path = item_path + "/fulltext"
  with_group_example(
    "group-fulltext-example",
    (req, conn) => {
      assert_eq(conn.read_all(), b"")
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Zotero-Server-ID": "group-fulltext-example",
      }
      let body = match req.path {
        path if path == change_path => "{\"FILE2345\":13}"
        path if path == item_path => {
          headers["Last-Modified-Version"] = "40"
          let attachment =
            #|{"key":"FILE2345","version":40,"library":{"type":"group","id":7},"data":{"itemType":"attachment"}}
          attachment
        }
        path if path == text_path => {
          headers["Last-Modified-Version"] = "13"
          let cache =
            #|{"content":"全文😀 indexed","indexedPages":1,"totalPages":3}
          cache
        }
        _ => fail("unexpected fulltext example request")
      }
      conn.send_response(200, "OK", extra_headers=headers)
      conn.text.write(body)
    },
    (client, paths) => {
      let fulltext = client.group_library(@sdk.GroupId::parse("7")).fulltext()
      let changes = fulltext.changes(0)
      let key = @sdk.ItemKey::parse(changes.versions.keys().next().unwrap())
      guard fulltext.get(key, length=3) is Read(first) &&
        first.next_offset is Some(next) else {
        fail("expected indexed content and a continuation")
      }
      guard fulltext.get(key, offset=next) is Read(second) else {
        fail("cache is no longer available")
      }
      // Requests aren't a snapshot. Don't concatenate stale fragments.
      assert_eq(first.fulltext_version.0, second.fulltext_version.0)
      assert_eq(first.content + second.content, "全文😀 indexed")
      assert_eq(second.indexed_pages, Some(1L))
      assert_eq(second.total_pages, Some(3L))
      assert_eq(second.next_offset, None)
      assert_eq(paths, [
        "/api/", change_path, item_path, text_path, item_path, text_path,
      ])
    },
  )
}
