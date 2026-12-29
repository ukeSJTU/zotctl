///|
fn reading_fixture_item(
  key : String,
  data : Json,
  personal~ : Bool = false,
) -> Json {
  let library : Json = if personal {
    { "type": "user", "id": 0 }
  } else {
    { "type": "group", "id": 7 }
  }
  { "key": key, "version": 7, "library": library, "data": data }
}

///|
async fn reading_fixture_reply(
  req : @http.RequestHeader,
  conn : @http.ServerConnection,
  body : Json,
  total? : Int32,
  status~ : Int32 = 200,
) -> Unit {
  assert_eq(conn.read_all(), b"")
  for
    name in ["Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie"] {
    assert_true(req.headers.get(name) is None)
  }
  let headers : Map[@http.CaseInsensitiveString, String] = {
    "Zotero-Server-ID": "reading-batch-fixture",
    "Last-Modified-Version": "7",
  }
  if total is Some(count) {
    headers["Total-Results"] = count.to_string()
  } else if body is Array(items) {
    headers["Total-Results"] = items.length().to_string()
  }
  conn.send_response(status, "Fixture", extra_headers=headers)
  conn.text.write(body.stringify())
}

///|
async test "reading batch excludes an attachment that is also a verified book in either input order" {
  let a = @sdk.ItemKey::parse("AAAA2345")
  let b = @sdk.ItemKey::parse("BBBB2345")
  let base = "/api/groups/7/items"
  let query = "/children?start=0&limit=100&sort=dateModified&direction=desc"
  let book = reading_fixture_item(a.0, {
    "itemType": "book",
    "abstractNote": "book A",
  })
  let owner = reading_fixture_item(b.0, { "itemType": "book" })
  let conflicting = reading_fixture_item(a.0, {
    "itemType": "attachment",
    "parentItem": b.0,
  })
  let sibling = reading_fixture_item("SAFE2345", {
    "itemType": "attachment",
    "parentItem": b.0,
  })
  for keys in [[a, b], [b, a]] {
    with_group_example(
      "reading-batch-fixture",
      (req, conn) => {
        let body : Json = match req.path {
          path if path == base + "/AAAA2345" => book
          path if path == base + "/BBBB2345" => owner
          path if path == base + "/AAAA2345" + query => []
          path if path == base + "/BBBB2345" + query => [conflicting, sibling]
          path if path == base + "/AAAA2345/fulltext" =>
            { "content": "wrong cache" }
          path if path == base + "/SAFE2345/fulltext" =>
            { "content": "safe cache" }
          _ => fail("unexpected reading request: \{req.path}")
        }
        reading_fixture_reply(req, conn, body)
      },
      (client, paths) => {
        let library = client.group_library(@sdk.GroupId::parse("7"))
        let batch = @reading.read(library, keys, selection=OnlyFulltext)
        guard batch.entries is [first, second] else {
          fail("expected two entries")
        }
        let (book_entry, owner_entry) = if keys[0].0 == a.0 {
          (first, second)
        } else {
          (second, first)
        }
        assert_true(
          book_entry.status is Success &&
          book_entry.parent is Some(item) &&
          item.key.0 == a.0,
        )
        assert_true(owner_entry.status is Partial)
        guard owner_entry.failures is [problem] &&
          problem.reason is SourceConflict else {
          fail("missing source conflict")
        }
        assert_eq(problem.key.0, a.0)
        guard owner_entry.attachments is Some([item]) else {
          fail("expected only the safe attachment")
        }
        assert_eq(item.item.key.0, "SAFE2345")
        assert_eq(item.fulltext.unwrap().content, "safe cache")
        assert_eq(paths.length(), 6)
        assert_eq(paths[5], base + "/SAFE2345/fulltext")
      },
    )
  }
}

///|
async fn expect_disputed_attachment(
  item : @sdk.Item,
  read : async () -> Unit,
) -> Unit {
  try read() catch {
    @sdk.ClientError(failure) => {
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.item_key.map(key => key.0), Some(item.key.0))
      assert_eq(failure.http_status, None)
    }
    err => raise err
  } noraise {
    _ => fail("disputed attachment accepted")
  }
}

///|
async test "reading resources refuse both claims of a shared child for direct annotation and cache reads" {
  let base = "/api/groups/7/items"
  let file = "FILE2345"
  let mut saw_a_children = false
  with_group_example(
    "reading-batch-fixture",
    (req, conn) => {
      let body : Json = match req.path {
        path if path == base + "/AAAA2345" =>
          reading_fixture_item("AAAA2345", { "itemType": "book" })
        path if path == base + "/BBBB2345" =>
          reading_fixture_item("BBBB2345", { "itemType": "book" })
        path if path.has_prefix(base + "/AAAA2345/children?") =>
          if saw_a_children {
            []
          } else {
            saw_a_children = true
            [
              reading_fixture_item(file, {
                "itemType": "attachment",
                "parentItem": "AAAA2345",
              }),
            ]
          }
        path if path.has_prefix(base + "/BBBB2345/children?") =>
          [
            reading_fixture_item(file, {
              "itemType": "attachment",
              "parentItem": "BBBB2345",
            }),
          ]
        path if path == base + "/FILE2345/fulltext" =>
          { "content": "ambiguous cache" }
        path if path.contains("itemType=annotation") => []
        _ => fail("unexpected reading request: \{req.path}")
      }
      reading_fixture_reply(req, conn, body)
    },
    (client, paths) => {
      let resources = client
        .group_library(@sdk.GroupId::parse("7"))
        .reading_resources()
      let a = resources.parent(@sdk.ItemKey::parse("AAAA2345"))
      let b = resources.parent(@sdk.ItemKey::parse("BBBB2345"))
      let first = resources.children(a)[0]
      let second = resources.children(b)[0]
      for item in [first, second] {
        expect_disputed_attachment(item, () => {
          ignore(resources.annotation_records([item]))
        })
        expect_disputed_attachment(item, () => {
          ignore(resources.attachment_fulltext(item))
        })
      }
      assert_eq(paths.length(), 5)
      assert_true(resources.children(a).is_empty())
      expect_disputed_attachment(second, () => {
        ignore(resources.annotation_records([second]))
      })
      expect_disputed_attachment(second, () => {
        ignore(resources.attachment_fulltext(second))
      })
      assert_eq(paths.length(), 6)
    },
  )
}

///|
async test "reading resources refuse a child that is also a verified book regardless of discovery order" {
  let base = "/api/groups/7/items"
  for book_first in [true, false] {
    with_group_example(
      "reading-batch-fixture",
      (req, conn) => {
        let body : Json = match req.path {
          path if path == base + "/AAAA2345" =>
            reading_fixture_item("AAAA2345", { "itemType": "book" })
          path if path == base + "/BBBB2345" =>
            reading_fixture_item("BBBB2345", { "itemType": "book" })
          path if path.has_prefix(base + "/BBBB2345/children?") =>
            [
              reading_fixture_item("AAAA2345", {
                "itemType": "attachment",
                "parentItem": "BBBB2345",
              }),
            ]
          path if path == base + "/AAAA2345/fulltext" =>
            { "content": "ambiguous cache" }
          path if path.contains("itemType=annotation") => []
          _ => fail("unexpected reading request: \{req.path}")
        }
        reading_fixture_reply(req, conn, body)
      },
      (client, paths) => {
        let resources = client
          .group_library(@sdk.GroupId::parse("7"))
          .reading_resources()
        let book = @sdk.ItemKey::parse("AAAA2345")
        if book_first {
          ignore(resources.parent(book))
        }
        let owner = resources.parent(@sdk.ItemKey::parse("BBBB2345"))
        let child = resources.children(owner)[0]
        if !book_first {
          ignore(resources.parent(book))
        }
        expect_disputed_attachment(child, () => {
          ignore(resources.annotation_records([child]))
        })
        expect_disputed_attachment(child, () => {
          ignore(resources.attachment_fulltext(child))
        })
        assert_eq(paths.length(), 4)
      },
    )
  }
}

///|
async test "reading batch never treats an annotation without a parent as unrelated" {
  let base = "/api/groups/7/items"
  with_group_example(
    "reading-batch-fixture",
    (req, conn) => {
      let body : Json = match req.path {
        path if path == base + "/AAAA2345" =>
          reading_fixture_item("AAAA2345", { "itemType": "book" })
        path if path.has_prefix(base + "/AAAA2345/children?") =>
          [
            reading_fixture_item("FILE2345", {
              "itemType": "attachment",
              "parentItem": "AAAA2345",
            }),
          ]
        path if path.contains("start=0&") &&
          path.contains("itemType=annotation") =>
          [
            reading_fixture_item("ANNA2345", {
              "itemType": "annotation",
              "parentItem": "FILE2345",
              "annotationType": "highlight",
            }),
          ]
        path if path.contains("start=1&") &&
          path.contains("itemType=annotation") =>
          [
            reading_fixture_item("ANNB2345", {
              "itemType": "annotation",
              "annotationType": "highlight",
            }),
          ]
        _ => fail("unexpected reading request: \{req.path}")
      }
      let total = if req.path.contains("itemType=annotation") {
        Some(2)
      } else {
        None
      }
      reading_fixture_reply(req, conn, body, total?)
    },
    (client, paths) => {
      let batch = @reading.read(
        client.group_library(@sdk.GroupId::parse("7")),
        [@sdk.ItemKey::parse("AAAA2345")],
        selection=OnlyAnnotations,
      )
      let entry = batch.entries[0]
      assert_true(entry.status is Partial)
      guard entry.failures
        is [{ stage: Annotations, reason: ResourceFailure(failure), .. }] else {
        fail("expected an annotation scan failure")
      }
      assert_true(failure.reason is InvalidResponse)
      assert_eq(failure.http_status, Some(200))
      guard entry.attachments is Some([attachment]) else {
        fail("expected the checked attachment")
      }
      assert_true(attachment.annotations is None)
      assert_eq(paths.length(), 5)
    },
  )
}

///|
async test "reading SDK reports a parent instance conflict and marks unstarted entries skipped" {
  let base = "/api/groups/7/items"
  with_group_example(
    "reading-batch-fixture",
    (req, conn) => {
      match req.path {
        path if path == base + "/AAAA2345" =>
          reading_fixture_reply(
            req,
            conn,
            reading_fixture_item("AAAA2345", {
              "itemType": "book",
              "abstractNote": "complete",
            }),
          )
        path if path == base + "/BBBB2345" =>
          reading_fixture_reply(req, conn, Json::null(), status=412)
        _ => fail("request after parent conflict: \{req.path}")
      }
    },
    (client, paths) => {
      let keys = ["AAAA2345", "BBBB2345", "CCCC2345"].map(@sdk.ItemKey::parse)
      let batch = @reading.read(
        client.group_library(@sdk.GroupId::parse("7")),
        keys,
        selection=OnlyAbstract,
      )
      guard batch.entries is [first, second, third] else {
        fail("expected three indexed entries")
      }
      assert_true(
        first.status is Success && first.abstract_note == Some("complete"),
      )
      assert_true(second.status is Failed && second.parent is None)
      assert_true(third.status is Skipped && third.parent is None)
      for entry in [second, third] {
        guard entry.failures
          is [{ stage: Parent, reason: ResourceFailure(cause), .. }] else {
          fail("expected typed parent failure")
        }
        assert_true(cause.reason is InstanceChanged)
        assert_eq(cause.http_status, Some(412))
      }
      assert_eq(paths, ["/api/", base + "/AAAA2345", base + "/BBBB2345"])
    },
  )
}

///|
async test "reading SDK discards an annotation scan on later 412 and does not attempt fulltext" {
  let base = "/api/groups/7/items"
  with_group_example(
    "reading-batch-fixture",
    (req, conn) => {
      match req.path {
        path if path == base + "/AAAA2345" =>
          reading_fixture_reply(
            req,
            conn,
            reading_fixture_item("AAAA2345", { "itemType": "book" }),
          )
        path if path == base + "/BBBB2345" =>
          reading_fixture_reply(
            req,
            conn,
            reading_fixture_item("BBBB2345", { "itemType": "book" }),
          )
        path if path.has_prefix(base + "/AAAA2345/children?") =>
          reading_fixture_reply(req, conn, [
            reading_fixture_item("FILE2345", {
              "itemType": "attachment",
              "parentItem": "AAAA2345",
            }),
          ])
        path if path.has_prefix(base + "/BBBB2345/children?") =>
          reading_fixture_reply(req, conn, [])
        path if path.contains("start=0&") &&
          path.contains("itemType=annotation") =>
          reading_fixture_reply(
            req,
            conn,
            [
              reading_fixture_item("ANNA2345", {
                "itemType": "annotation",
                "parentItem": "FILE2345",
                "annotationType": "highlight",
              }),
            ],
            total=2,
          )
        path if path.contains("start=1&") &&
          path.contains("itemType=annotation") =>
          reading_fixture_reply(req, conn, Json::null(), status=412)
        _ => fail("request after annotation page conflict: \{req.path}")
      }
    },
    (client, paths) => {
      let keys = ["AAAA2345", "BBBB2345"].map(@sdk.ItemKey::parse)
      let batch = @reading.read(
        client.group_library(@sdk.GroupId::parse("7")),
        keys,
        selection=WithFulltext,
      )
      guard batch.entries is [affected, complete] else {
        fail("expected two entries")
      }
      assert_true(affected.status is Partial && affected.parent is Some(_))
      assert_true(
        complete.status is Success &&
        complete.attachments is Some([]) &&
        complete.failures.is_empty(),
      )
      guard affected.attachments is Some([attachment]) else {
        fail("expected a verified attachment")
      }
      assert_true(attachment.annotations is None && attachment.fulltext is None)
      guard affected.failures is [scan, cache] &&
        scan.stage is Annotations &&
        cache.stage is Fulltext else {
        fail("expected typed scan failure and blocked cache stage")
      }
      for failure in [scan, cache] {
        guard failure.reason is ResourceFailure(cause) else {
          fail("expected SDK resource failure")
        }
        assert_true(cause.reason is InstanceChanged)
        assert_eq(cause.http_status, Some(412))
      }
      assert_eq(paths.length(), 7)
      assert_true(
        paths[6].contains("start=1&") &&
        paths[6].contains("itemType=annotation"),
      )
    },
  )
}

///|
async test "reading resources do not allow a child scan for an unverified parent" {
  let base = "/api/users/0/items"
  with_group_example(
    "reading-batch-fixture",
    (req, conn) => {
      let key = match req.path {
        path if path == base + "/AAAA2345" => "AAAA2345"
        path if path == base + "/BBBB2345" => "BBBB2345"
        _ => fail("unexpected child scan: \{req.path}")
      }
      let item = reading_fixture_item(
        key,
        { "itemType": "book" },
        personal=true,
      )
      if key == "BBBB2345" {
        conn.send_response(200, "Unchecked", extra_headers={
          "Last-Modified-Version": "7",
        })
        conn.text.write(item.stringify())
      } else {
        reading_fixture_reply(req, conn, item)
      }
    },
    (client, paths) => {
      let library = client.personal_library()
      let resources = library.reading_resources()
      ignore(resources.parent(@sdk.ItemKey::parse("AAAA2345")))
      let unchecked = library.items().get(@sdk.ItemKey::parse("BBBB2345"))
      try ignore(resources.children(unchecked)) catch {
        @sdk.ClientError(cause) => assert_true(cause.reason is InputError)
        err => raise err
      } noraise {
        _ => fail("child scan accepted an unchecked parent")
      }
      assert_eq(paths, ["/api/", base + "/AAAA2345", base + "/BBBB2345"])
    },
  )
}

///|
async test "reading SDK retains typed attachments and isolates the same key across libraries" {
  let base = "/api/users/0/items"
  with_group_example(
    "reading-batch-fixture",
    (req, conn) => {
      let body : Json = match req.path {
        path if path == base + "/AAAA2345" =>
          reading_fixture_item(
            "AAAA2345",
            { "itemType": "book", "abstractNote": "personal abstract" },
            personal=true,
          )
        path if path == base + "/BBBB2345" =>
          reading_fixture_item(
            "BBBB2345",
            { "itemType": "book" },
            personal=true,
          )
        "/api/groups/7/items/AAAA2345" =>
          reading_fixture_item("AAAA2345", {
            "itemType": "book",
            "abstractNote": "group abstract",
          })
        path if path.has_prefix(base + "/AAAA2345/children?") =>
          [
            reading_fixture_item(
              "ATTA2345",
              { "itemType": "attachment", "parentItem": "AAAA2345" },
              personal=true,
            ),
            reading_fixture_item(
              "ATTB2345",
              { "itemType": "attachment", "parentItem": "AAAA2345" },
              personal=true,
            ),
          ]
        path if path.has_prefix(base + "/BBBB2345/children?") =>
          [
            reading_fixture_item(
              "NATA2345",
              {
                "itemType": "note",
                "parentItem": "BBBB2345",
                "note": "<p>second note</p>",
              },
              personal=true,
            ),
          ]
        path if path.contains("itemType=annotation") =>
          [
            reading_fixture_item(
              "ANNA2345",
              {
                "itemType": "annotation",
                "parentItem": "ATTA2345",
                "annotationType": "futureKind",
              },
              personal=true,
            ),
          ]
        _ => fail("unexpected reading request: \{req.path}")
      }
      reading_fixture_reply(req, conn, body)
    },
    (client, paths) => {
      let a = @sdk.ItemKey::parse("AAAA2345")
      let b = @sdk.ItemKey::parse("BBBB2345")
      let personal = @reading.read(client.personal_library(), [a, a, b])
      assert_true(personal.library is Personal)
      guard personal.entries is [first, second] else {
        fail("expected two unique parents")
      }
      assert_eq(first.index, 0)
      assert_eq(first.abstract_note, Some("personal abstract"))
      assert_true(first.status is Success && first.parent.unwrap().key.0 == a.0)
      guard first.attachments is Some([one, two]) else {
        fail("expected two attachments")
      }
      guard one.annotations is Some([annotation]) else {
        fail("expected matching annotation")
      }
      assert_eq(annotation.parent.0, one.item.key.0)
      assert_eq(annotation.item.key.0, "ANNA2345")
      assert_eq(annotation.annotation_type, "futureKind")
      assert_true(
        annotation.annotation_page_label is None &&
        one.fulltext is None &&
        two.annotations is Some([]),
      )
      assert_true(
        second.index == 2 &&
        second.status is Success &&
        second.attachments is Some([]),
      )
      guard second.notes is Some([note]) else {
        fail("expected one direct note")
      }
      assert_eq(note.parent.unwrap().0, b.0)
      assert_eq(note.note, "<p>second note</p>")
      let group = @reading.read(
        client.group_library(@sdk.GroupId::parse("7")),
        [a],
        selection=OnlyAbstract,
      )
      assert_true(group.library is Group(id) && id.0 == 7L)
      assert_eq(group.server_id.0, personal.server_id.0)
      assert_eq(group.entries[0].abstract_note, Some("group abstract"))
      assert_true(
        group.entries[0].notes is None && group.entries[0].attachments is None,
      )
      assert_eq(paths.length(), 7)
      assert_eq(paths[6], "/api/groups/7/items/AAAA2345")
    },
  )
}

///|
async test "reading SDK rejects a matched annotation reusing a verified book or child key" {
  let base = "/api/groups/7/items"
  for conflicting_key in ["AAAA2345", "NATA2345"] {
    with_group_example(
      "reading-batch-fixture",
      (req, conn) => {
        let body : Json = match req.path {
          path if path == base + "/AAAA2345" =>
            reading_fixture_item("AAAA2345", {
              "itemType": "book",
              "abstractNote": "verified abstract",
            })
          path if path.has_prefix(base + "/AAAA2345/children?") =>
            [
              reading_fixture_item("FILE2345", {
                "itemType": "attachment",
                "parentItem": "AAAA2345",
              }),
              reading_fixture_item("NATA2345", {
                "itemType": "note",
                "parentItem": "AAAA2345",
                "note": "verified note",
              }),
            ]
          path if path.contains("start=0&") &&
            path.contains("itemType=annotation") =>
            [
              reading_fixture_item("ANNA2345", {
                "itemType": "annotation",
                "parentItem": "FILE2345",
                "annotationType": "highlight",
              }),
            ]
          path if path.contains("start=1&") &&
            path.contains("itemType=annotation") =>
            [
              reading_fixture_item(conflicting_key, {
                "itemType": "annotation",
                "parentItem": "FILE2345",
                "annotationType": "highlight",
              }),
            ]
          _ => fail("unexpected reading request: \{req.path}")
        }
        let total = if req.path.contains("itemType=annotation") {
          Some(2)
        } else {
          None
        }
        reading_fixture_reply(req, conn, body, total?)
      },
      (client, paths) => {
        let group = client.group_library(@sdk.GroupId::parse("7"))
        let batch = @reading.read(group, [@sdk.ItemKey::parse("AAAA2345")])
        let entry = batch.entries[0]
        assert_true(entry.status is Partial)
        assert_eq(entry.abstract_note, Some("verified abstract"))
        guard entry.notes is Some([note]) &&
          entry.attachments is Some([attachment]) else {
          fail("expected verified note and attachment")
        }
        assert_eq(note.note, "verified note")
        assert_eq(attachment.item.key.0, "FILE2345")
        assert_true(attachment.annotations is None)
        guard entry.failures
          is [{ stage: Annotations, reason: ResourceFailure(cause), .. }] else {
          fail("expected typed scan failure")
        }
        assert_true(cause.reason is InvalidResponse)
        assert_eq(cause.item_key.map(key => key.0), Some(conflicting_key))
        assert_eq(cause.http_status, Some(200))
        assert_eq(paths.length(), 5)
      },
    )
  }
}

///|
async test "reading resources reject old attachments when a successful rescan omits or retypes them" {
  let base = "/api/groups/7/items"
  for retyped in [false, true] {
    let mut scans = 0
    with_group_example(
      "reading-batch-fixture",
      (req, conn) => {
        let body : Json = match req.path {
          path if path == base + "/AAAA2345" =>
            reading_fixture_item("AAAA2345", { "itemType": "book" })
          path if path.has_prefix(base + "/AAAA2345/children?") => {
            scans += 1
            if scans == 1 {
              [
                reading_fixture_item("FILE2345", {
                  "itemType": "attachment",
                  "parentItem": "AAAA2345",
                }),
              ]
            } else {
              let replacement = reading_fixture_item("NEWF2345", {
                "itemType": "attachment",
                "parentItem": "AAAA2345",
              })
              if retyped {
                [
                  reading_fixture_item("FILE2345", {
                    "itemType": "note",
                    "parentItem": "AAAA2345",
                    "note": "not an attachment",
                  }),
                  replacement,
                ]
              } else {
                [replacement]
              }
            }
          }
          path if path.contains("itemType=annotation") => []
          path if path == base + "/FILE2345/fulltext" => { "content": "stale" }
          path if path == base + "/NEWF2345/fulltext" =>
            { "content": "replacement" }
          _ => fail("unexpected reading request: \{req.path}")
        }
        reading_fixture_reply(req, conn, body)
      },
      (client, paths) => {
        let resources = client
          .group_library(@sdk.GroupId::parse("7"))
          .reading_resources()
        let parent = resources.parent(@sdk.ItemKey::parse("AAAA2345"))
        let old = resources.children(parent)[0]
        let current = resources.children(parent)
        let replacement = current[current.length() - 1]
        try ignore(resources.annotation_records([old])) catch {
          @sdk.ClientError(cause) =>
            assert_true(cause.reason is InputError && cause.http_status is None)
          err => raise err
        } noraise {
          _ => fail("stale attachment was accepted by annotation_records")
        }
        try ignore(resources.attachment_fulltext(old)) catch {
          @sdk.ClientError(cause) =>
            assert_true(cause.reason is InputError && cause.http_status is None)
          err => raise err
        } noraise {
          _ => fail("stale attachment was accepted by attachment_fulltext")
        }
        assert_eq(paths.length(), 4)
        guard resources.attachment_fulltext(replacement) is Read(text) else {
          fail("expected replacement cache")
        }
        assert_eq(text.content, "replacement")
        assert_eq(paths[4], base + "/NEWF2345/fulltext")
      },
    )
  }
}
