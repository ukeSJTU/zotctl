///|
fn reading_item(key : String, library : Json, data : Json) -> Json {
  { "key": key, "version": 7, "library": library, "data": data }
}

///|
async fn reading_detail(conn : @http.ServerConnection, item : Json) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": "groups-fixture",
    "Last-Modified-Version": "7",
  })
  conn.write(@utf8.encode(item.stringify()))
}

///|
async test "Notes::get preserves exact body and same-key library provenance" {
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(req.headers.get("Zotero-Server-ID"), Some("groups-fixture"))
      assert_eq(conn.read_all(), b"")
      let (library, data) : (Json, Json) = match req.path {
        "/api/users/0/items/ABCD2345" =>
          (
            { "type": "user", "id": 77 },
            {
              "itemType": "note",
              "note": " <p>raw &amp;\r\n</p> ",
              "future": true,
            },
          )
        "/api/groups/7/items/ABCD2345" =>
          (
            { "type": "group", "id": 7 },
            { "itemType": "note", "note": "", "parentItem": "PPPP2345" },
          )
        _ => fail("unexpected note route")
      }
      reading_detail(conn, reading_item("ABCD2345", library, data))
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let personal = client.personal_library().notes().get(key)
      let group = client
        .group_library(@zotctl.GroupId::parse("7"))
        .notes()
        .get(key)
      assert_eq(personal.note, " <p>raw &amp;\r\n</p> ")
      assert_true(personal.parent is None)
      assert_true(personal.item.library is Personal)
      assert_true(personal.item.raw is { "data": { "future": True, .. }, .. })
      assert_eq(group.note, "")
      assert_eq(group.parent.map(key => key.0), Some("PPPP2345"))
      assert_true(group.item.library is Group(id) && id.0 == 7L)
      assert_eq(group.item.key.0, key.0)
      assert_eq(group.item.version.0, 7L)
      assert_eq(group.item.server_id.0, "groups-fixture")
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/items/ABCD2345", "/api/groups/7/items/ABCD2345",
      ])
    },
  )
}

///|
async test "Annotations::get preserves unknown type and opaque optional fields without reading ancestors" {
  with_groups(
    (req, conn) => {
      assert_eq(req.path, "/api/groups/7/items/AAAA2345")
      reading_detail(
        conn,
        reading_item("AAAA2345", { "type": "group", "id": 7 }, {
          "itemType": "annotation",
          "parentItem": "ATTA2345",
          "annotationType": "futureKind",
          "annotationText": "摘录",
          "annotationComment": "",
          "annotationColor": "#ffffff",
          "annotationSortIndex": "00003|000012|00120",
          "annotationPosition": "not parsed",
          "extra": 42,
        }),
      )
    },
    (client, requests) => {
      let record = client
        .group_library(@zotctl.GroupId::parse("7"))
        .annotations()
        .get(@zotctl.ItemKey::parse("AAAA2345"))
      assert_eq(record.parent.0, "ATTA2345")
      assert_eq(record.annotation_type, "futureKind")
      assert_eq(record.annotation_text, Some("摘录"))
      assert_eq(record.annotation_comment, Some(""))
      assert_eq(record.annotation_color, Some("#ffffff"))
      assert_eq(record.annotation_sort_index, Some("00003|000012|00120"))
      assert_eq(record.annotation_page_label, None)
      assert_eq(record.annotation_position, Some("not parsed"))
      assert_true(
        record.item.raw is { "data": { "extra": Number(42, ..), .. }, .. },
      )
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/groups/7/items/AAAA2345",
      ])
    },
  )
}

///|
async fn reading_page(
  conn : @http.ServerConnection,
  entries : Array[Json],
  total : Int32,
  version~ : String = "11",
) -> Unit {
  conn.send_response(200, "OK", extra_headers={
    "Zotero-Server-ID": "groups-fixture",
    "Last-Modified-Version": version,
    "Total-Results": total.to_string(),
  })
  conn.write(@utf8.encode(Json::array(entries).stringify()))
}

///|
async test "Notes::list validates the book and pages after filtering its direct children" {
  let library : Json = { "type": "user", "id": 77 }
  let paths = [
    "/api/", "/api/users/0/items/PPPP2345", "/api/users/0/items/PPPP2345/children?start=0&limit=100&sort=dateModified&direction=desc",
  ]
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      match req.path {
        path if path == paths[1] =>
          reading_detail(
            conn,
            reading_item("PPPP2345", library, { "itemType": "book" }),
          )
        path if path == paths[2] =>
          reading_page(
            conn,
            [
              reading_item("NATE2345", library, {
                "itemType": "note",
                "parentItem": "PPPP2345",
                "note": "first",
              }),
              reading_item("ATTA2345", library, {
                "itemType": "attachment",
                "parentItem": "PPPP2345",
              }),
              reading_item("NATF2345", library, {
                "itemType": "note",
                "parentItem": "PPPP2345",
                "note": "second",
              }),
              reading_item("NATG2345", library, {
                "itemType": "note",
                "parentItem": "PPPP2345",
                "note": "third",
              }),
            ],
            4,
          )
        _ => fail("unexpected note children route")
      }
    },
    (client, requests) => {
      let result = client
        .personal_library()
        .notes()
        .list(parent=@zotctl.ItemKey::parse("PPPP2345"), start=1, limit=1)
      assert_eq(result.total, 3)
      assert_eq(result.start, 1)
      assert_eq(result.limit, Some(1))
      assert_eq(result.next_start, Some(2))
      assert_eq(result.version.0, 11L)
      assert_eq(result.entries.map(note => (note.item.key.0, note.note)), [
        ("NATF2345", "second"),
      ])
      assert_eq(requests.map(req => req.path), paths)
    },
  )
}

///|
async test "Notes::list without a parent reads typed group pages including independent notes" {
  let library : Json = { "type": "group", "id": 7 }
  let paths = [
    "/api/", "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&itemType=note",
    "/api/groups/7/items?start=1&limit=1&sort=dateModified&direction=desc&itemType=note",
  ]
  with_groups(
    (req, conn) => {
      match req.path {
        path if path == paths[1] =>
          reading_page(
            conn,
            [
              reading_item("NATA2345", library, {
                "itemType": "note",
                "note": "independent",
              }),
            ],
            2,
          )
        path if path == paths[2] =>
          reading_page(
            conn,
            [
              reading_item("NATB2345", library, {
                "itemType": "note",
                "parentItem": "PPPP2345",
                "note": "child",
              }),
            ],
            2,
          )
        _ => fail("unexpected typed note route")
      }
    },
    (client, requests) => {
      let page = client
        .group_library(@zotctl.GroupId::parse("7"))
        .notes()
        .list(all=true)
      assert_eq(
        page.entries.map(record => {
          (record.parent.map(key => key.0), record.note)
        }),
        [(None, "independent"), (Some("PPPP2345"), "child")],
      )
      assert_eq(page.total, 2)
      assert_eq(page.next_start, None)
      assert_eq(page.limit, None)
      assert_eq(requests.map(req => req.path), paths)
    },
  )
}

///|
fn reading_annotation(
  key : String,
  library : Json,
  parent : String,
  kind : String,
) -> Json {
  reading_item(key, library, {
    "itemType": "annotation",
    "parentItem": parent,
    "annotationType": kind,
  })
}

///|
async test "Annotations::list scans the selected library then filters exact attachment and type before paging" {
  let library : Json = { "type": "group", "id": 7 }
  let paths = [
    "/api/", "/api/groups/7/items/ATTA2345", "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc&itemType=annotation",
    "/api/groups/7/items?start=2&limit=3&sort=dateModified&direction=desc&itemType=annotation",
  ]
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(conn.read_all(), b"")
      match req.path {
        path if path == paths[1] =>
          reading_detail(
            conn,
            reading_item("ATTA2345", library, {
              "itemType": "attachment",
              "parentItem": "PPPP2345",
            }),
          )
        path if path == paths[2] =>
          reading_page(
            conn,
            [
              reading_annotation("AAAA2345", library, "ATTA2345", "highlight"),
              reading_annotation("AAAB2345", library, "ATTB2345", "highlight"),
            ],
            5,
          )
        path if path == paths[3] =>
          reading_page(
            conn,
            [
              reading_annotation("AAAC2345", library, "ATTA2345", "underline"),
              reading_annotation("AAAD2345", library, "ATTA2345", "highlight"),
              reading_annotation("AAAE2345", library, "ATTA2345", "Highlight"),
            ],
            5,
          )
        _ => fail("unexpected annotation list route")
      }
    },
    (client, requests) => {
      let page = client
        .group_library(@zotctl.GroupId::parse("7"))
        .annotations()
        .list(
          @zotctl.ItemKey::parse("ATTA2345"),
          annotation_type="highlight",
          start=1,
          limit=1,
        )
      assert_eq(page.entries.map(record => record.item.key.0), ["AAAD2345"])
      assert_eq(page.entries[0].annotation_page_label, None)
      assert_eq(page.total, 2)
      assert_eq(page.next_start, None)
      assert_eq(requests.map(req => req.path), paths)
    },
  )
}

///|
async test "Notes::get rejects malformed note fields without treating empty note bodies as missing" {
  let samples : Array[Json] = [
    { "itemType": "note" },
    { "itemType": "note", "note": Json::null() },
    { "itemType": "note", "note": "secret", "parentItem": false },
    { "itemType": "note", "note": "secret", "parentItem": "bad" },
    { "itemType": "note", "note": "secret", "parentItem": "NATA2345" },
  ]
  let mut index = 0
  with_groups(
    (_, conn) => {
      reading_detail(
        conn,
        reading_item("NATA2345", { "type": "user", "id": 77 }, samples[index]),
      )
      index += 1
    },
    (client, requests) => {
      let notes = client.personal_library().notes()
      for _ in samples {
        let f = expect_failure(() => {
          ignore(notes.get(@zotctl.ItemKey::parse("NATA2345")))
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(200))
      }
      assert_eq(requests.length(), samples.length() + 1)
    },
  )
}

///|
async test "Annotation reads preserve nonempty whitespace-only stored types" {
  let library : Json = { "type": "user", "id": 77 }
  let mark = reading_annotation("AAAA2345", library, "ATTA2345", " \t")
  let typed_path = "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc&itemType=annotation"
  with_groups(
    (req, conn) => {
      match req.path {
        "/api/users/0/items/AAAA2345" => reading_detail(conn, mark)
        "/api/users/0/items/ATTA2345" =>
          reading_detail(
            conn,
            reading_item("ATTA2345", library, { "itemType": "attachment" }),
          )
        path if path == typed_path => reading_page(conn, [mark], 1)
        _ => fail("unexpected annotation request")
      }
    },
    (client, requests) => {
      let annotations = client.personal_library().annotations()
      assert_eq(
        annotations.get(@zotctl.ItemKey::parse("AAAA2345")).annotation_type,
        " \t",
      )
      let page = annotations.list(@zotctl.ItemKey::parse("ATTA2345"))
      assert_eq(page.entries.map(record => record.annotation_type), [" \t"])
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/items/AAAA2345", "/api/users/0/items/ATTA2345", typed_path,
      ])
    },
  )
}

///|
async test "Annotations::get rejects missing or invalid required fields and every non-string optional field" {
  let library : Json = { "type": "user", "id": 77 }
  let samples : Array[Json] = [
    { "itemType": "annotation", "annotationType": "highlight" },
    {
      "itemType": "annotation",
      "parentItem": "bad",
      "annotationType": "highlight",
    },
    {
      "itemType": "annotation",
      "parentItem": "AAAA2345",
      "annotationType": "highlight",
    },
    { "itemType": "annotation", "parentItem": "ATTA2345" },
    { "itemType": "annotation", "parentItem": "ATTA2345", "annotationType": 1 },
    { "itemType": "annotation", "parentItem": "ATTA2345", "annotationType": "" },
  ]
  for
    name in [
      "annotationText", "annotationComment", "annotationColor", "annotationSortIndex",
      "annotationPageLabel", "annotationPosition",
    ] {
    let fields : Map[String, Json] = {
      "itemType": "annotation",
      "parentItem": "ATTA2345",
      "annotationType": "highlight",
    }
    fields[name] = Json::null()
    samples.push(Json::object(fields))
  }
  let mut index = 0
  with_groups(
    (_, conn) => {
      reading_detail(conn, reading_item("AAAA2345", library, samples[index]))
      index += 1
    },
    (client, requests) => {
      let annotations = client.personal_library().annotations()
      for _ in samples {
        let f = expect_failure(() => {
          ignore(annotations.get(@zotctl.ItemKey::parse("AAAA2345")))
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(200))
      }
      assert_eq(requests.length(), samples.length() + 1)
    },
  )
}

///|
async test "Read details and collection anchors distinguish a valid but unsuitable item type from malformed input" {
  with_groups(
    (_, conn) => {
      reading_detail(
        conn,
        reading_item("AAAA2345", { "type": "user", "id": 77 }, {
          "itemType": "webPage",
        }),
      )
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("AAAA2345")
      let library = client.personal_library()
      let calls : Array[async () -> Unit] = [
        () => ignore(library.notes().get(key)),
        () => ignore(library.annotations().get(key)),
        () => ignore(library.notes().list(parent=key)),
        () => ignore(library.annotations().list(key)),
      ]
      for call in calls {
        let f = expect_failure(call)
        assert_true(f.reason is InputError)
        assert_eq(f.http_status, Some(200))
        assert_eq(f.item_key.map(key => key.0), Some("AAAA2345"))
      }
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/items/AAAA2345", "/api/users/0/items/AAAA2345", "/api/users/0/items/AAAA2345",
        "/api/users/0/items/AAAA2345",
      ])
    },
  )
}

///|
async test "Notes::list rejects mixed personal library IDs across unanchored pages" {
  let mut index = 0
  with_groups(
    (_, conn) => {
      let (key, id) = if index == 0 {
        ("NATA2345", 77)
      } else {
        ("NATB2345", 88)
      }
      index += 1
      reading_page(
        conn,
        [
          reading_item(key, { "type": "user", "id": id }, {
            "itemType": "note",
            "note": "private",
          }),
        ],
        2,
      )
    },
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(client.personal_library().notes().list(limit=1))
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc&itemType=note",
        "/api/users/0/items?start=1&limit=1&sort=dateModified&direction=desc&itemType=note",
      ])
    },
  )
}

///|
async test "Notes::list rejects conflicting duplicates, missing pages, and unstable scan metadata" {
  let library : Json = { "type": "user", "id": 77 }
  let first = reading_item("NATA2345", library, {
    "itemType": "note",
    "note": "old",
  })
  let second = reading_item("NATB2345", library, {
    "itemType": "note",
    "note": "later",
  })
  let changed = reading_item("NATA2345", library, {
    "itemType": "note",
    "note": "changed",
  })
  let cases = [
    ([changed], 2, "11"),
    ([first], 2, "11"),
    ([], 2, "11"),
    ([second], 2, "12"),
    ([second], 3, "11"),
  ]
  for (rest, total, version) in cases {
    let mut index = 0
    with_groups(
      (_, conn) => {
        if index == 0 {
          reading_page(conn, [first], 2)
        } else {
          reading_page(conn, rest, total, version~)
        }
        index += 1
      },
      (client, requests) => {
        let f = expect_failure(() => {
          ignore(client.personal_library().notes().list(limit=1))
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(200))
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Reading lists reject wrong group, direct parent, typed route, and structurally invalid unrelated annotations" {
  let group : Json = { "type": "group", "id": 7 }
  let other : Json = { "type": "group", "id": 8 }
  let cases = [
    (
      "note",
      reading_item("NATA2345", other, {
        "itemType": "note",
        "note": "wrong group",
      }),
    ),
    ("note", reading_item("NATA2345", group, { "itemType": "attachment" })),
    (
      "children",
      reading_item("NATA2345", group, {
        "itemType": "note",
        "note": "wrong parent",
        "parentItem": "QQQQ2345",
      }),
    ),
    (
      "annotation",
      reading_item("AAAA2345", group, {
        "itemType": "annotation",
        "parentItem": "ATTB2345",
        "annotationType": "highlight",
        "annotationPosition": 8,
      }),
    ),
  ]
  for (route, row) in cases {
    with_groups(
      (req, conn) => {
        match req.path {
          "/api/groups/7/items/PPPP2345" =>
            reading_detail(
              conn,
              reading_item("PPPP2345", group, { "itemType": "book" }),
            )
          "/api/groups/7/items/ATTA2345" =>
            reading_detail(
              conn,
              reading_item("ATTA2345", group, { "itemType": "attachment" }),
            )
          path if path.contains("/groups/7/items") =>
            reading_page(conn, [row], 1)
          _ => fail("unexpected list route")
        }
      },
      (client, requests) => {
        let library = client.group_library(@zotctl.GroupId::parse("7"))
        let f = expect_failure(() => {
          match route {
            "note" => ignore(library.notes().list())
            "children" =>
              ignore(
                library.notes().list(parent=@zotctl.ItemKey::parse("PPPP2345")),
              )
            _ =>
              ignore(
                library.annotations().list(@zotctl.ItemKey::parse("ATTA2345")),
              )
          }
        })
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.http_status, Some(200))
        assert_eq(requests.length(), if route == "note" { 2 } else { 3 })
      },
    )
  }
}

///|
async test "Reading record success requires one nonblank binding-matched resource instance header" {
  for
    header in [
      "", "Zotero-Server-ID: \t\r\n", "Zotero-Server-ID: groups-fixture\r\nzotero-server-id: groups-fixture\r\n",
      "Zotero-Server-ID: foreign\r\n",
    ] {
    with_raw_attachment_service(
      conn => {
        conn.write(
          @utf8.encode(
            "HTTP/1.1 200 OK\r\n\{header}Last-Modified-Version: 7\r\nTotal-Results: 0\r\nContent-Length: 2\r\nConnection: close\r\n\r\n[]",
          ),
        )
      },
      (client, requests) => {
        let notes = client.personal_library().notes()
        let f = expect_failure(() => ignore(notes.list()))
        let detail = expect_failure(() => {
          ignore(notes.get(@zotctl.ItemKey::parse("NATA2345")))
        })
        for failure in [f, detail] {
          assert_true(
            if header.contains("foreign") {
              failure.reason is InstanceChanged
            } else {
              failure.reason is InvalidResponse
            },
          )
          assert_eq(failure.http_status, Some(200))
        }
        assert_eq(requests.length(), 3)
      },
    )
  }
}

///|
async test "Reading discovery rejects comma-joined instance identity before requesting a record" {
  with_groups(
    (_, conn) => {
      reading_detail(
        conn,
        reading_item("NATA2345", { "type": "user", "id": 77 }, {
          "itemType": "note",
          "note": "untrusted",
        }),
      )
    },
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .notes()
          .get(@zotctl.ItemKey::parse("NATA2345")),
        )
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
      assert_eq(requests.map(req => req.path), ["/api/"])
    },
    instance="groups-fixture,groups-fixture",
  )
}

///|
async test "Reading discovery rejects an undecodable required header without retry or resource request" {
  with_raw_attachment_service(
    _ => fail("strict discovery must not request a resource"),
    (client, requests) => {
      let failure = expect_failure(() => {
        ignore(
          client
          .personal_library()
          .notes()
          .get(@zotctl.ItemKey::parse("NATA2345")),
        )
      })
      assert_eq(
        (failure.reason is InvalidResponse, requests),
        (true, ["GET /api/ HTTP/1.1"]),
      )
      assert_eq(failure.operation, "server_info")
      assert_eq(failure.http_status, None)
    },
    root_response=b"HTTP/1.1 200 OK\r\nX-Zotero-Version: 10.0.11\r\nZotero-API-Version: 3\r\nZotero-Schema-Version: 44\r\nZotero-Server-ID: \xff\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
  )
}

///|
async test "Notes::list distinguishes personal row IDs beyond double precision" {
  let mut index = 0
  with_groups(
    (_, conn) => {
      let (key, id) = if index == 0 {
        ("NATA2345", "9007199254740992")
      } else {
        ("NATB2345", "9007199254740993")
      }
      index += 1
      reading_page(
        conn,
        [
          reading_item(
            key,
            { "type": "user", "id": Json::number(9007199254740992.0, repr=id) },
            { "itemType": "note", "note": "sample" },
          ),
        ],
        2,
      )
    },
    (client, requests) => {
      let f = expect_failure(() => {
        ignore(client.personal_library().notes().list())
      })
      assert_true(f.reason is InvalidResponse)
      assert_eq(f.http_status, Some(200))
      assert_eq(requests.length(), 3)
    },
  )
}

///|
async test "Annotations::get isolates same-key personal and group records on one binding" {
  let key = @zotctl.ItemKey::parse("AAAA2345")
  with_groups(
    (req, conn) => {
      assert_true(req.meth is Get)
      assert_eq(req.headers.get("Zotero-API-Key"), None)
      match req.path {
        "/api/users/0/items/AAAA2345" =>
          reading_detail(
            conn,
            reading_annotation(
              key.0,
              { "type": "user", "id": 77 },
              "ATTA2345",
              "highlight",
            ),
          )
        "/api/groups/7/items/AAAA2345" =>
          reading_detail(
            conn,
            reading_annotation(
              key.0,
              { "type": "group", "id": 7 },
              "ATTB2345",
              "underline",
            ),
          )
        _ => fail("unexpected annotation detail route")
      }
    },
    (client, requests) => {
      let first = client.personal_library().annotations().get(key)
      let second = client
        .group_library(@zotctl.GroupId::parse("7"))
        .annotations()
        .get(key)
      assert_true(first.item.library is Personal)
      assert_true(second.item.library is Group(id) && id.0 == 7L)
      assert_eq(first.parent.0, "ATTA2345")
      assert_eq(second.parent.0, "ATTB2345")
      assert_eq(first.annotation_type, "highlight")
      assert_eq(second.annotation_type, "underline")
      assert_eq(first.item.server_id.0, second.item.server_id.0)
      assert_eq(requests.map(req => req.path), [
        "/api/", "/api/users/0/items/AAAA2345", "/api/groups/7/items/AAAA2345",
      ])
    },
  )
}
