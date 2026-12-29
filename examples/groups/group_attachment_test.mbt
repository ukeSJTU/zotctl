///|
async test "independent Native SDK consumer reads group attachment locations" {
  let file = "/api/groups/9007199254740993/items/FILE2345/file"
  let view = "/api/groups/9007199254740993/items/FILE2345/file/view"
  with_group_example(
    "group-attachment-example",
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      let url = if req.path == file {
        "file:///example/article%20file.pdf"
      } else if req.path == view {
        "file:///C:/example/view%2Cfile.pdf"
      } else {
        fail("unexpected attachment request")
      }
      conn.send_response(302, "Found", extra_headers={
        "Zotero-Server-ID": "group-attachment-example",
        "Location": url,
      })
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let key = @sdk.ItemKey::parse("FILE2345")
      let attachments : @sdk.Attachments = client
        .group_library(id)
        .attachments()
      let location : @sdk.AttachmentLocation = attachments.file_location(key)
      let view_location : @sdk.AttachmentLocation = attachments.view_location(
        key,
      )
      for result in [location, view_location] {
        assert_eq(result.server_id.0, "group-attachment-example")
        assert_eq(result.key.0, "FILE2345")
        assert_true(result.library is Group(group_id) && group_id.0 == id.0)
      }
      // These are synthetic URLs; applications should not log attachment URLs.
      assert_eq(location.url, "file:///example/article%20file.pdf")
      assert_eq(view_location.url, "file:///C:/example/view%2Cfile.pdf")
      assert_eq(paths, ["/api/", file, view])
    },
  )
}
