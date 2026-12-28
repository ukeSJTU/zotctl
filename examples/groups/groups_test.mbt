///|
async fn with_group_example(
  server_id : String,
  respond : async (@http.RequestHeader, @http.ServerConnection) -> Unit,
  run : async (@sdk.Client, Array[String]) -> Unit,
  allow_write~ : Bool = false,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let paths = []
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| tasks => {
      tasks.spawn_bg(no_wait=true) <| () => {
        server.run_forever() <| ((req, conn) => {
          paths.push(req.path)
          if !allow_write || req.path == "/api/" {
            assert_true(req.meth is Get)
          }
          if req.path == "/api/" {
            conn.send_response(200, "OK", extra_headers={
              "X-Zotero-Version": "10.0.11",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": "44",
              "Zotero-Server-ID": server_id,
            })
          } else {
            assert_eq(req.headers.get("Zotero-Server-ID"), Some(server_id))
            respond(req, conn)
          }
          conn.end_response()
        })
      }
      run(
        @sdk.Client::new(base_url="http://\{server.local_addr()}/api/"),
        paths,
      )
    }
  })
}

///|
async test "independent Native SDK consumer reads two group pages" {
  with_group_example(
    "groups-example",
    (req, conn) => {
      let id = match req.path {
        "/api/users/0/groups?start=0&limit=1" => "9007199254740993"
        "/api/users/0/groups?start=1&limit=1" => "7"
        _ => fail("unexpected group list example request")
      }
      conn.send_response(200, "OK", extra_headers={ "Total-Results": "2" })
      conn.text.write(
        "[{\"id\":\{id},\"version\":2,\"data\":{\"id\":\{id},\"version\":2,\"name\":\"Sample group\"}}]",
      )
    },
    (client, paths) => {
      let first = client.list_groups(limit=1)
      guard first.entries is [first_entry] else {
        fail("expected one group on the first page")
      }
      let id : @sdk.GroupId = first_entry.id
      assert_eq(id.0, @sdk.GroupId::parse("9007199254740993").0)
      assert_eq(first_entry.server_id.0, "groups-example")
      guard first.next_start is Some(start) else { fail("expected next page") }
      let second = client.list_groups(start~, limit=1)
      guard second.entries is [second_entry] else {
        fail("expected one group on the second page")
      }
      assert_eq(second_entry.id.0, 7L)
      assert_eq(second_entry.server_id.0, "groups-example")
      assert_eq(second.next_start, None)
      assert_eq(paths, [
        "/api/", "/api/users/0/groups?start=0&limit=1", "/api/users/0/groups?start=1&limit=1",
      ])
    },
  )
}

///|
async test "independent Native SDK consumer reads group metadata by ID" {
  with_group_example(
    "groups-detail-example",
    (req, conn) => {
      assert_eq(req.path, "/api/users/0/groups/9007199254740993")
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      conn.send_response(200, "OK", extra_headers={
        "Zotero-Server-ID": "groups-detail-example",
        "Last-Modified-Version": "9007199254740995",
      })
      let body =
        #|{"id":9007199254740993,"version":9007199254740995,"data":{"id":9007199254740993,"version":9007199254740995,"name":"Sample group"}}
      conn.text.write(body)
    },
    (client, paths) => {
      let group = client.get_group(@sdk.GroupId::parse("9007199254740993"))
      let version : @sdk.GroupMetadataVersion = group.version
      assert_eq(group.id.0, 9007199254740993L)
      assert_eq(version.0, 9007199254740995L)
      assert_eq(group.server_id.0, "groups-detail-example")
      assert_eq(group.name, "Sample group")
      assert_eq(paths, ["/api/", "/api/users/0/groups/9007199254740993"])
    },
  )
}

///|
async test "independent Native SDK consumer reads metadata from a group library" {
  with_group_example(
    "group-library-example",
    (req, conn) => {
      assert_eq(req.path, "/api/groups/9007199254740993")
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": "0",
      })
      let body =
        #|{"id":9007199254740993,"version":0,"data":{"id":9007199254740993,"version":0,"name":"Sample group"}}
      conn.text.write(body)
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let library : @sdk.Library = client.group_library(id)
      ignore(library.items())
      ignore(library.notes())
      assert_true(paths.is_empty())
      let group : @sdk.Group = library.group_info()
      assert_eq(group.id.0, id.0)
      assert_eq(group.version.0, 0L)
      assert_eq(group.name, "Sample group")
      assert_eq(group.server_id.0, "group-library-example")
      assert_eq(paths, ["/api/", "/api/groups/9007199254740993"])
    },
  )
}

///|
async test "independent Native SDK consumer reads and revalidates a group item" {
  with_group_example(
    "group-item-example",
    (req, conn) => {
      assert_eq(req.path, "/api/groups/9007199254740993/items/ABCD2345")
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      match req.headers.get("If-Modified-Since-Version") {
        None => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "9007199254740995",
          })
          let body =
            #|{"key":"ABCD2345","version":9007199254740995,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"book","title":"Sample group book"}}
          conn.text.write(body)
        }
        Some("9007199254740995") => conn.send_response(304, "Not Modified")
        Some(_) => fail("unexpected cached version")
      }
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let key = @sdk.ItemKey::parse("ABCD2345")
      let items : @sdk.Items = client.group_library(id).items()
      assert_true(paths.is_empty())
      let cached : @sdk.Item = items.get(key)
      let library : @sdk.LibraryId = cached.library
      assert_true(library is Group(group) && group.0 == id.0)
      assert_eq(cached.server_id.0, "group-item-example")
      assert_true(
        cached.data is Bibliography(book) && book.title == "Sample group book",
      )
      assert_true(items.get_if_modified(key, cached) is NotModified)
      assert_eq(paths, [
        "/api/", "/api/groups/9007199254740993/items/ABCD2345", "/api/groups/9007199254740993/items/ABCD2345",
      ])
    },
  )
}

///|
async test "independent Native SDK consumer lists and revalidates a group top page" {
  let route = "/api/groups/9007199254740993/items/top?start=0&limit=10&sort=dateModified&direction=desc"
  with_group_example(
    "group-page-example",
    (req, conn) => {
      assert_eq(req.path, route)
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      match req.headers.get("If-Modified-Since-Version") {
        None => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "9007199254740997",
            "Total-Results": "1",
          })
          let body =
            #|[{"key":"FILE2345","version":2,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"attachment"}}]
          conn.text.write(body)
        }
        Some("9007199254740997") => conn.send_response(304, "Not Modified")
        Some(_) => fail("expected the cached library version")
      }
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let items = client.group_library(id).items()
      let cached : @sdk.Page[@sdk.Item] = items.list(top=true, limit=10)
      assert_eq(cached.server_id.0, "group-page-example")
      assert_eq(cached.version.0, 9007199254740997L)
      guard cached.entries is [{ library: Group(group), data: Attachment, .. }] else {
        fail("expected an independent group attachment")
      }
      assert_eq(group.0, id.0)
      assert_true(cached.next_start is None)
      assert_true(
        items.list_if_modified(cached, top=true, limit=10) is NotModified,
      )
      assert_eq(paths, ["/api/", route, route])
    },
  )
}

///|
async test "independent Native SDK consumer reads explicitly selected group items" {
  let route = "/api/groups/9007199254740993/items?start=0&limit=100&sort=dateModified&direction=desc&itemKey=ABCD2345,ZZZZ2345"
  with_group_example(
    "group-lookup-example",
    (req, conn) => {
      assert_eq(req.path, route)
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": "9007199254740997",
        "Total-Results": "2",
      })
      let body =
        #|[{"key":"NATE2345","version":3,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","parentItem":"ABCD2345"}},
        #|{"key":"ABCD2345","version":2,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"book","title":"Selected book"}}]
      conn.text.write(body)
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let items = client.group_library(id).items()
      let report : @sdk.LookupReport = items.get_many([
        "ABCD2345", "bad", "ABCD2345", "ZZZZ2345",
      ])
      guard report.entries
        is [
          { index: 0, key: "ABCD2345", result: Found(item), },
          { index: 1, key: "bad", result: InvalidKey, },
          { index: 3, key: "ZZZZ2345", result: Missing, },
        ] else {
        fail("expected only the explicitly selected keys")
      }
      assert_true(item.library is Group(group) && group.0 == id.0)
      assert_eq(item.version.0, 2L)
      assert_true(
        item.data is Bibliography(book) && book.title == "Selected book",
      )
      assert_true(
        report.server_id is Some(server) && server.0 == "group-lookup-example",
      )
      assert_true(
        report.version is Some(version) && version.0 == 9007199254740997L,
      )
      assert_true(report.warnings.is_empty())
      assert_eq(paths, ["/api/", route])
    },
  )
}

///|
async test "independent Native SDK consumer searches a group and resolves a child hit" {
  let route = "/api/groups/9007199254740993/items?start=0&limit=100&sort=dateModified&direction=desc&q=sample&qmode=titleCreatorYear"
  let parent = "/api/groups/9007199254740993/items/ABCD2345"
  with_group_example(
    "group-search-example",
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      if req.path == route {
        conn.send_response(200, "OK", extra_headers={
          "Total-Results": "1",
          "Last-Modified-Version": "5",
        })
        let body =
          #|[{"key":"NATE2345","version":3,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"note","parentItem":"ABCD2345","note":"A sample hit"}}]
        conn.text.write(body)
      } else {
        assert_eq(req.path, parent)
        conn.send_response(200, "OK", extra_headers={
          "Last-Modified-Version": "2",
        })
        let body =
          #|{"key":"ABCD2345","version":2,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"book","title":"Book found through its note"}}
        conn.text.write(body)
      }
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let items = client.group_library(id).items()
      let query = @sdk.ItemQuery::new(keyword="sample")
      let page : @sdk.Page[@sdk.Item] = items.search(query, all=true)
      guard page.entries is [item] else {
        fail("expected the note's parent book")
      }
      assert_true(item.library is Group(group) && group.0 == id.0)
      assert_true(
        item.data is Bibliography(book) &&
        book.title == "Book found through its note",
      )
      assert_eq(page.sources.get(item.key.0), Some(["NATE2345"]))
      assert_eq(page.version.0, 5L)
      assert_eq(paths, ["/api/", route, parent])
    },
  )
}

///|
async test "independent Native SDK consumer exports selected group items as BibTeX" {
  let preflight = "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&itemKey=ABCD2345"
  let conversion = "/api/groups/7/items/top?itemKey=ABCD2345&format=bibtex"
  let text = "@book{groupGuide,title={Group Guide}}\n"
  with_group_example(
    "group-export-example",
    (req, conn) => {
      match req.path {
        path if path == preflight => {
          conn.send_response(200, "OK", extra_headers={
            "Total-Results": "2",
            "Last-Modified-Version": "4",
          })
          let body =
            #|[{"key":"NATE2345","version":2,"library":{"type":"group","id":7},"data":{"itemType":"note","parentItem":"ABCD2345"}},{"key":"ABCD2345","version":3,"library":{"type":"group","id":7},"data":{"itemType":"book","title":"Group Guide"}}]
          conn.text.write(body)
        }
        path if path == conversion => {
          conn.send_response(200, "OK", extra_headers={
            "Content-Type": "text/plain; charset=utf-8",
          })
          conn.text.write(text)
        }
        _ => fail("unexpected group export request")
      }
    },
    (client, paths) => {
      let items = client.group_library(@sdk.GroupId::parse("7")).items()
      let key = @sdk.ItemKey::parse("ABCD2345")
      assert_eq(items.export_items([key], BibTeX), text)
      assert_eq(paths, ["/api/", preflight, conversion])
    },
  )
}

///|
async test "independent Native SDK consumer discovers a library target and reads its metadata" {
  let catalog = "/api/users/0/groups?start=0&limit=1"
  let detail = "/api/groups/9007199254740993"
  with_group_example(
    "library-example",
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      let body =
        #|{"id":9007199254740993,"version":4,"data":{"id":9007199254740993,"version":4,"name":"Sample group"}}
      match req.path {
        path if path == catalog => {
          conn.send_response(200, "OK", extra_headers={ "Total-Results": "1" })
          conn.text.write("[" + body + "]")
        }
        path if path == detail => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "4",
          })
          conn.text.write(body)
        }
        _ => fail("unexpected resource request")
      }
    },
    (client, paths) => {
      let first : @sdk.LibraryList = client.list_libraries(limit=1)
      guard first.entries is [Personal] && first.next_start is Some(start) else {
        fail("expected personal followed by a group page")
      }
      let next = client.list_libraries(start~, limit=1)
      guard next.entries is [Group(group)] else {
        fail("expected group metadata")
      }
      assert_eq(next.next_start, None)
      assert_eq(next.server_id.0, first.server_id.0)
      assert_eq(group.server_id.0, "library-example")
      let cli_target = "group:\{group.id.0}"
      assert_eq(cli_target, "group:9007199254740993")
      // Choosing the target and obtaining its Items handle are offline.
      // Reading metadata does not establish access or give a library version.
      let library = client.group_library(group.id)
      ignore(library.items())
      assert_eq(paths, ["/api/", catalog, catalog])
      let info = library.group_info()
      assert_eq(info.id.0, group.id.0)
      assert_eq(info.server_id.0, next.server_id.0)
      assert_eq(info.name, "Sample group")
      assert_eq(info.version.0, 4L)
      assert_eq(paths, ["/api/", catalog, catalog, detail])
    },
  )
}

///|
async test "independent Native SDK consumer reads a group book, its attachment and a synthetic annotation" {
  let book_path = "/api/groups/9007199254740993/items/ABCD2345"
  let children_path = book_path +
    "/children?start=0&limit=20&sort=dateModified&direction=desc"
  let marks_path = "/api/groups/9007199254740993/items/FILE2345/children?start=0&limit=20&sort=dateModified&direction=desc"
  with_group_example(
    "group-children-example",
    (req, conn) => {
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      match req.path {
        path if path == book_path => {
          conn.send_response(200, "OK", extra_headers={
            "Last-Modified-Version": "4",
          })
          let body =
            #|{"key":"ABCD2345","version":4,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"book","title":"Sample book"}}
          conn.text.write(body)
        }
        path if path == children_path => {
          conn.send_response(200, "OK", extra_headers={
            "Total-Results": "1",
            "Last-Modified-Version": "9007199254740997",
          })
          let body =
            #|[{"key":"FILE2345","version":5,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"attachment","parentItem":"ABCD2345"}}]
          conn.text.write(body)
        }
        path if path == marks_path => {
          conn.send_response(200, "OK", extra_headers={
            "Total-Results": "1",
            "Last-Modified-Version": "9007199254740998",
            "Zotero-Server-ID": "group-children-example",
          })
          let body =
            #|[{"key":"MARK2345","version":6,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"annotation","parentItem":"FILE2345"}}]
          conn.text.write(body)
        }
        _ => fail("unexpected direct-child example request")
      }
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let items = client.group_library(id).items()
      let book = items.get(@sdk.ItemKey::parse("ABCD2345"))
      assert_true(
        book.data is Bibliography(data) && data.title == "Sample book",
      )
      let attachments : @sdk.Page[@sdk.Item] = items.children(book.key)
      guard attachments.entries is [attachment] && attachment.data is Attachment else {
        fail("expected one attachment directly below the book")
      }
      let marks : @sdk.Page[@sdk.Item] = items.children(attachment.key)
      guard marks.entries is [annotation] && annotation.data is Annotation else {
        fail("expected one annotation in the synthetic service response")
      }
      assert_eq(attachments.version.0, 9007199254740997L)
      assert_eq(marks.version.0, 9007199254740998L)
      assert_eq(attachments.server_id.0, "group-children-example")
      assert_eq(marks.server_id.0, attachments.server_id.0)
      for
        (item, parent) in [(attachment, book.key), (annotation, attachment.key)] {
        assert_true(item.library is Group(group) && group.0 == id.0)
        assert_eq(item.server_id.0, book.server_id.0)
        assert_true(
          item.raw is { "data": { "parentItem": String(link), .. }, .. } &&
          link == parent.0,
        )
      }
      assert_eq(paths, ["/api/", book_path, children_path, marks_path])
    },
  )
}

///|
async test "independent Native SDK consumer previews a new child note in a group" {
  let parent = "/api/groups/9007199254740993/items/ABCD2345"
  with_group_example(
    "group-note-preview-example",
    (req, conn) => {
      assert_eq(req.path, parent)
      assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
      assert_eq(conn.read_all(), b"")
      conn.send_response(200, "OK", extra_headers={
        "Last-Modified-Version": "9007199254740995",
      })
      let body =
        #|{"key":"ABCD2345","version":9007199254740995,"library":{"type":"group","id":9007199254740993},"data":{"itemType":"book","title":"Group guide"}}
      conn.text.write(body)
    },
    (client, paths) => {
      let id = @sdk.GroupId::parse("9007199254740993")
      let items = client.group_library(id).items()
      let key = @sdk.ItemKey::parse("ABCD2345")
      let draft = @sdk.NewItem::note(Text("Scope & limits"), parent=key)
      let plan : @sdk.CreatePreview = items.preview_create(draft)
      assert_eq(plan.server_id.0, "group-note-preview-example")
      assert_true(plan.library is Group(group) && group.0 == id.0)
      assert_true(plan.parent is Some(parent_key) && parent_key.0 == "ABCD2345")
      assert_true(
        plan.parent_version is Some(version) && version.0 == 9007199254740995L,
      )
      assert_eq(plan.after, {
        "itemType": "note",
        "parentItem": "ABCD2345",
        "note": "<p>Scope &amp; limits</p>",
      })
      assert_eq(paths, ["/api/", parent])
    },
  )
}
