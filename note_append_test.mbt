///|
async test "Notes::preview_append preserves same-key personal and group snapshots and appends exactly once" {
  with_note_client(
    (req, conn) => {
      match req.path {
        "/api/users/0/items/ABCD2345" =>
          note_detail(conn, { "itemType": "note", "note": "" })
        "/api/groups/7/items/ABCD2345" =>
          note_detail(
            conn,
            {
              "itemType": "note",
              "note": "旧 &amp;\r\n<p>重复</p>",
              "parentItem": "EFGH2345",
            },
            version=9007199254740993L,
            library={ "type": "group", "id": 7 },
          )
        _ => fail("unexpected append detail route")
      }
    },
    (client, requests) => {
      let key = @zotctl.ItemKey::parse("ABCD2345")
      let personal = client
        .personal_library()
        .notes()
        .preview_append(key, Text("A & <B>\r\n第二行"))
      let group = client
        .group_library(@zotctl.GroupId::parse("7"))
        .notes()
        .preview_append(key, Html("<p>重复</p>"))
      for preview in [personal, group] {
        assert_true(preview.changed)
        assert_eq(preview.server_id.0, "note-fixture")
        assert_eq(preview.key.0, key.0)
      }
      assert_true(personal.library is Personal && personal.parent is None)
      assert_eq(personal.version.0, 7L)
      assert_eq(personal.before, "")
      assert_eq(personal.after, "<p>A &amp; &lt;B&gt;<br>第二行</p>")
      assert_true(group.library is Group(id) && id.0 == 7L)
      assert_eq(group.parent.map(k => k.0), Some("EFGH2345"))
      assert_eq(group.version.0, 9007199254740993L)
      assert_eq(group.before, "旧 &amp;\r\n<p>重复</p>")
      assert_eq(group.after, "旧 &amp;\r\n<p>重复</p><p>重复</p>")
      check_note_requests(requests, [
        "/api/", "/api/users/0/items/ABCD2345", "/api/", "/api/groups/7/items/ABCD2345",
      ])
    },
  )
}

///|
async test "Notes::preview_append inserts inside only the outer schema container without reserializing" {
  let cases = [
    (
      " \t<div data-schema-version=\"9\" data-citation-items=\"%5B%7B%7D%5D\" title='x > y'><div><p>旧 &amp; 😀</p></div></div>\r\n\u000c",
      " \t<div data-schema-version=\"9\" data-citation-items=\"%5B%7B%7D%5D\" title='x > y'><div><p>旧 &amp; 😀</p></div><p>新<br /><img alt='x > y'/></p></div>\r\n\u000c",
    ),
    (
      "<div data-schema-version=\"0\" ></div>", "<div data-schema-version=\"0\" ><p>新<br /><img alt='x > y'/></p></div>",
    ),
    (
      "<div title='data-schema-version'>data-schema-version</div>", "<div title='data-schema-version'>data-schema-version</div><p>新<br /><img alt='x > y'/></p>",
    ),
  ]
  for (old, merged) in cases {
    with_note_service(
      (_, conn) => note_detail(conn, { "itemType": "note", "note": old }),
      (library, requests) => {
        let preview = library
          .notes()
          .preview_append(
            @zotctl.ItemKey::parse("ABCD2345"),
            Html("<p>新<br /><img alt='x > y'/></p>"),
          )
        assert_eq(preview.before, old)
        assert_eq(preview.after, merged)
        check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
      },
    )
  }
}

///|
async test "Notes::preview_append rejects browser-reparented shapes and accepts explicit nested lists and tables" {
  let bad = [
    "<ul><li><div><li>旧</li></div></li></ul>", "<p>text<div>block</div></p>", "<em><p>block</p></em>",
    "<a><span><a>nested</a></span></a>", "<table><tbody><td>wrong parent</td></tbody></table>",
    "<table><tr><div>not a cell</div></tr></table>", "<tr><td>not in table</td></tr>",
    "<figure><div><figcaption>not direct</figcaption></div></figure>", "<ol>\u00a0<li>non-ASCII whitespace is text</li></ol>",
    "<colgroup><img></colgroup>",
  ]
  for html in bad {
    check_append_rejection(
      "<div data-schema-version=\"9\">" + html + "</div>",
      Html("<p>DraftMarker</p>"),
    )
    check_append_rejection("<p>OldMarker</p>", Html(html))
  }
  with_note_service(
    (_, conn) => {
      note_detail(conn, {
        "itemType": "note",
        "note": "<div data-schema-version=\"9\"><ul><li><div><ol>\t<li>旧</li></ol></div></li></ul></div>",
      })
    },
    (library, requests) => {
      let preview = library
        .notes()
        .preview_append(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html(
            "<table><colgroup><col /></colgroup><thead><tr><th>标题</th></tr></thead><tbody><tr><td><figure><img><figcaption>新</figcaption></figure></td></tr></tbody><tfoot><tr><td>尾</td></tr></tfoot></table>",
          ),
        )
      assert_eq(
        preview.after,
        "<div data-schema-version=\"9\"><ul><li><div><ol>\t<li>旧</li></ol></div></li></ul><table><colgroup><col /></colgroup><thead><tr><th>标题</th></tr></thead><tbody><tr><td><figure><img><figcaption>新</figcaption></figure></td></tr></tbody><tfoot><tr><td>尾</td></tr></tfoot></table></div>",
      )
      check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
    },
  )
}

///|
async fn check_append_rejection(
  old : String,
  fragment : @zotctl.NoteBody,
) -> Unit {
  with_note_service(
    (_, conn) => {
      note_detail(conn, {
        "itemType": "note",
        "note": old,
        "extra": "ResponseMarker",
      })
    },
    (library, requests) => {
      let failure = expect_failure(() => {
        ignore(
          library
          .notes()
          .preview_append(@zotctl.ItemKey::parse("ABCD2345"), fragment),
        )
      })
      check_note_failure(
        failure,
        reason => reason is InputError,
        operation="notes.preview_append",
      )
      check_note_requests(requests, ["/api/", "/api/users/0/items/ABCD2345"])
    },
  )
}

///|
async test "Notes::preview_append refuses ambiguous HTML and never lets the new fragment escape" {
  for
    html in [
      "<!-- </div> -->", "<!doctype html>", "<script>text</script>", "<p title=\"<strong>text</strong>\">x</p>",
      "<p title='x' TITLE=\"y\">x</p>", "<p title =\"x\">x</p>", "<p title=\"x\"id='y'>x</p>",
      "<p 1title='x'>x</p>", "<p\u00a0title='x'>x</p>", "<p title=x>x</p>", "<p title='x>x</p>",
      "<p>x</p >", "<p><strong>x</p></strong>", "<p/>", "<br></br>", "</div><p>新</p>",
      "text < text", "<DIV>text</DIV>",
    ] {
    check_append_rejection(html, Html("<p>DraftMarker</p>"))
    check_append_rejection(
      "<div data-schema-version=\"9\"><p>OldMarker</p></div>",
      Html(html),
    )
  }
  for
    old in [
      "<div data-schema-version=\"9\"><p>OldMarker</p>", "<div data-schema-version=\"9\"></div><div></div>",
      "<div></div><div data-schema-version=\"9\"></div>", "OldMarker<div data-schema-version=\"9\"></div>",
      "<div data-schema-version=\"9\"></div>\u00a0", "<DIV data-schema-version=\"9\"></DIV>",
      "<div DATA-SCHEMA-VERSION=\"9\"></div>", "<div class='x' data-schema-version=\"9\"></div>",
      "<div data-schema-version='9'></div>", "<div data-schema-version=\"\"></div>",
      "<div data-schema-version=\"９\"></div>", "<p data-schema-version=\"9\"></p>",
      "<div data-schema-version=\"9\"><div data-schema-version=\"9\"></div></div>",
    ] {
    check_append_rejection(old, Html("<p>DraftMarker</p>"))
  }
  check_append_rejection(
    "<p>OldMarker</p>",
    Html("<div data-schema-version=\"9\"></div>"),
  )
}

///|
async test "Notes::preview_append rejects blank and NUL fragments before making any requests" {
  with_note_client((_, _) => fail("unexpected detail request"), (
    client,
    requests,
  ) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    for
      notes in [
        client.personal_library().notes(),
        client.group_library(@zotctl.GroupId::parse("7")).notes(),
      ] {
      for text in ["", " \t\r\n\u3000\u00a0", "DraftMarker\u0000tail"] {
        for body in [@zotctl.NoteBody::Text(text), @zotctl.NoteBody::Html(text)] {
          let failure = expect_failure(() => {
            ignore(notes.preview_append(key, body))
          })
          check_note_failure(
            failure,
            reason => reason is InputError,
            operation="notes.preview_append",
            status=None,
            key=None,
          )
          assert_true(requests.is_empty())
        }
      }
    }
  })
}

///|
async test "Notes::preview_append retries only the failed same-library detail GET" {
  let mut attempts = 0
  with_note_client(
    (_, conn) => {
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "ResponseMarker", extra_headers={
          "Retry-After": "0",
          "Zotero-Server-ID": "note-fixture",
        })
      } else {
        note_detail(conn, { "itemType": "note", "note": "OldMarker" }, library={
          "type": "group",
          "id": 7,
        })
      }
    },
    (client, requests) => {
      let preview = client
        .group_library(@zotctl.GroupId::parse("7"))
        .notes()
        .preview_append(@zotctl.ItemKey::parse("ABCD2345"), Text("DraftMarker"))
      assert_eq(preview.before, "OldMarker")
      assert_eq(preview.after, "OldMarker<p>DraftMarker</p>")
      check_note_requests(requests, [
        "/api/", "/api/groups/7/items/ABCD2345", "/api/groups/7/items/ABCD2345",
      ])
      assert_eq(attempts, 2)
    },
  )
}

///|
priv struct AppendFailureExpectation {
  reason : (@zotctl.Reason) -> Bool
  operation : String
  status : Int32
  key : String?
}

///|
priv struct AppendFailureFixture {
  respond : async (@http.ServerConnection) -> Unit
  expected : AppendFailureExpectation
}

///|
async fn append_group_detail(
  conn : @http.ServerConnection,
  data : Json,
  version~ : Int64 = 7L,
  instance~ : String? = Some("note-fixture"),
) -> Unit {
  note_detail(conn, data, version~, instance~, library={
    "type": "group",
    "id": 7,
  })
}

///|
async test "Notes::preview_append gives strict read and snapshot errors precedence over fragment syntax" {
  let invalid_read : AppendFailureExpectation = {
    reason: r => r is InvalidResponse,
    operation: "items.get",
    status: 200,
    key: None,
  }
  let unsuitable_snapshot : AppendFailureExpectation = {
    reason: r => r is InputError,
    operation: "notes.preview_append",
    status: 200,
    key: Some("ABCD2345"),
  }
  let invalid_snapshot : AppendFailureExpectation = {
    ..unsuitable_snapshot,
    reason: r => r is InvalidResponse,
  }
  let note : Json = { "itemType": "note", "note": "OldMarker" }
  let cases : Array[AppendFailureFixture] = [
    {
      respond: conn => {
        note_detail(conn, note, library={ "type": "user", "id": 7 })
      },
      expected: invalid_read,
    },
    {
      respond: conn => append_group_detail(conn, note, instance=None),
      expected: invalid_read,
    },
    {
      respond: conn => {
        conn.send_response(404, "ResponseMarker")
        conn.write(b"OldMarker")
      },
      expected: {
        reason: r => r is NotFound,
        operation: "items.get",
        status: 404,
        key: Some("ABCD2345"),
      },
    },
    {
      respond: conn => {
        append_group_detail(conn, { "itemType": "book", "title": "OldMarker" })
      },
      expected: unsuitable_snapshot,
    },
    {
      respond: conn => {
        append_group_detail(conn, {
          "itemType": "note",
          "note": "OldMarker",
          "deleted": true,
        })
      },
      expected: unsuitable_snapshot,
    },
    {
      respond: conn => append_group_detail(conn, note, version=0L),
      expected: unsuitable_snapshot,
    },
    {
      respond: conn => {
        append_group_detail(conn, { "itemType": "note", "note": ["OldMarker"] })
      },
      expected: invalid_snapshot,
    },
    {
      respond: conn => {
        append_group_detail(conn, {
          "itemType": "note",
          "note": "OldMarker\u0000",
        })
      },
      expected: invalid_snapshot,
    },
  ]
  for fixture in cases {
    with_note_client((_, conn) => (fixture.respond)(conn), (client, requests) => {
      let notes = client.group_library(@zotctl.GroupId::parse("7")).notes()
      let failure = expect_failure(() => {
        ignore(
          notes.preview_append(
            @zotctl.ItemKey::parse("ABCD2345"),
            Html("<script>DraftMarker</script>"),
          ),
        )
      })
      let expected = fixture.expected
      check_note_failure(
        failure,
        expected.reason,
        operation=expected.operation,
        status=Some(expected.status),
        key=expected.key,
      )
      check_note_requests(requests, ["/api/", "/api/groups/7/items/ABCD2345"])
    })
  }
}
