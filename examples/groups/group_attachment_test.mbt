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

///|
async test "independent Native SDK consumer reads group attachment file_url" {
  let path = "/api/groups/9007199254740993/items/FILE2345/file/view/url"
  let url = "file:///C:/example/%E4%B8%AD%2C+file.pdf"
  with_group_example(
    "group-attachment-example",
    (req, conn) => {
      assert_eq(req.path, path)
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": "group-attachment-example",
        "Content-Type": "text/plain; charset=UTF-8",
      })
      conn.text.write(url)
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let key = @sdk.ItemKey::parse("FILE2345")
      let result : @sdk.AttachmentLocation = client
        .group_library(id)
        .attachments()
        .file_url(key)
      assert_eq(result.server_id.0, "group-attachment-example")
      assert_eq(result.key.0, "FILE2345")
      assert_true(result.library is Group(group_id) && group_id.0 == id.0)
      // Only the fixture URL may be printed by test assertions.
      assert_eq(result.url, url)
      assert_eq(paths, ["/api/", path])
    },
  )
}

///|
async test "independent Native SDK consumer discovers a group attachment and reads its file URL" {
  let parent_path = "/api/groups/7/items/PPPP2345"
  let children_path = parent_path + "/children?start=0&limit=100&sort=dateModified&direction=desc"
  let detail_path = "/api/groups/7/items/AAAA2345"
  let url_path = detail_path + "/file/view/url"
  let parent =
    #|{"key":"PPPP2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"book","title":"Synthetic parent"}}
  let pdf =
    #|{"key":"AAAA2345","version":2,"library":{"type":"group","id":7},"data":{"itemType":"attachment","linkMode":"imported_file","parentItem":"PPPP2345","contentType":"application/pdf","future":true}}
  let note =
    #|{"key":"NNNN2345","version":1,"library":{"type":"group","id":7},"data":{"itemType":"note","parentItem":"PPPP2345"}}
  with_group_example("group-attachment-example", (req, conn) => {
    assert_true(req.meth is Get)
    assert_eq(conn.read_all(), b"")
    let headers : Map[@http.CaseInsensitiveString, String] = {
      "Zotero-Server-ID": "group-attachment-example",
    }
    let body = if req.path == parent_path {
      headers["Last-Modified-Version"] = "1"
      parent
    } else if req.path == children_path {
      headers["Last-Modified-Version"] = "2"
      headers["Total-Results"] = "2"
      "[\{note},\{pdf}]"
    } else if req.path == detail_path {
      headers["Last-Modified-Version"] = "2"
      pdf
    } else {
      assert_eq(req.path, url_path)
      headers["Content-Type"] = "text/plain"
      "file:///example/fixture.pdf"
    }
    conn.send_response(200, "Fixture", extra_headers=headers)
    conn.text.write(body)
  }, (client, paths) => {
    let attachments = client.group_library(@sdk.GroupId::parse("7")).attachments()
    let parent = @sdk.ItemKey::parse("PPPP2345")
    let result = attachments.list(parent, all=true)
    assert_eq(result.total, 1)
    let detail = attachments.get(result.entries[0].key)
    assert_eq(detail.version.0, 2L)
    assert_true(detail.raw is {"data": {"future": true, ..}, ..})
    // The address is synthetic. The SDK does not decode or open it.
    assert_eq(attachments.file_url(detail.key).url, "file:///example/fixture.pdf")
    assert_eq(paths, ["/api/", parent_path, children_path, detail_path, url_path])
  })
}
