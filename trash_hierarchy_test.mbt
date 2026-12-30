///|
async fn with_trash_rows(
  rows : Array[Json],
  run : async (@zotctl.Items) -> Unit,
) -> Unit {
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      check_item_request(req, None)
      send_trash_fixture(conn, rows)
    },
    (client, _) => {
      run(client.group_library(@zotctl.GroupId::parse("7")).items())
    },
  )
}

///|
async test "Items::list_trash explains an embedded image by its directly deleted note" {
  let rows = [
    trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "NATE2345",
      "linkMode": "embedded_image",
      "contentType": "image/png",
    }),
    trash_fixture_item("NATE2345", "note", {
      "deleted": true,
      "parentItem": "BAAK2345",
    }),
  ]
  with_trash_rows(rows, items => {
    let page = items.list_trash()
    let files = page.entries.filter(row => row.item.key.0 == "FILE2345")
    guard files is [{ source: Inherited(ancestor), .. }] else {
      fail("expected inherited image")
    }
    assert_eq(ancestor.0, "NATE2345")
    assert_true(
      page.entries.filter(row => row.item.key.0 == "NATE2345")[0].source
      is Direct,
    )
  })
}

///|
async test "Items::list_trash explains an annotation by its directly deleted reader attachment" {
  let rows = [
    trash_fixture_item("MARK2345", "annotation", { "parentItem": "FILE2345" }),
    trash_fixture_item("FILE2345", "attachment", {
      "linkMode": "imported_file",
      "contentType": "application/pdf",
      "deleted": true,
    }),
  ]
  with_trash_rows(rows, items => {
    let page = items.list_trash()
    let marks = page.entries.filter(row => row.item.key.0 == "MARK2345")
    guard marks is [{ source: Inherited(ancestor), .. }] else {
      fail("expected inherited annotation")
    }
    assert_eq(ancestor.0, "FILE2345")
  })
}

///|
async test "Items::list_trash explains an annotation by the deleted book above its attachment" {
  let rows = [
    trash_fixture_item("MARK2345", "annotation", { "parentItem": "FILE2345" }),
    trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "BAAK2345",
      "linkMode": "imported_file",
      "contentType": "application/pdf",
    }),
    trash_fixture_item("BAAK2345", "book", { "deleted": true }),
  ]
  with_trash_rows(rows, items => {
    let page = items.list_trash()
    let marks = page.entries.filter(row => row.item.key.0 == "MARK2345")
    guard marks is [{ source: Inherited(ancestor), .. }] else {
      fail("expected inherited annotation")
    }
    assert_eq(ancestor.0, "BAAK2345")
  })
}

///|
async test "Items::list_trash rejects a directly deleted annotation without a parent key" {
  let row = trash_fixture_item("MARK2345", "annotation", { "deleted": true })
  with_trash_rows([row], items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects a directly deleted embedded image without a note key" {
  let row = trash_fixture_item("FILE2345", "attachment", {
    "deleted": true,
    "linkMode": "embedded_image",
    "contentType": "image/png",
  })
  with_trash_rows([row], items => {
    let failure = expect_failure(() => ignore(items.list_trash()))
    assert_true(failure.reason is InvalidResponse)
  })
}

///|
async test "Items::list_trash rejects directly deleted book with contradictory parent key" {
  let row = trash_fixture_item("BAAK2345", "book", {
    "deleted": true,
    "parentItem": "NATE2345",
  })
  with_trash_rows([row], items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects annotations attached to a linked URL" {
  let rows = [
    trash_fixture_item("MARK2345", "annotation", {
      "parentItem": "FILE2345",
      "deleted": true,
    }),
    trash_fixture_item("FILE2345", "attachment", {
      "linkMode": "linked_url",
      "contentType": "text/html",
      "deleted": true,
    }),
  ]
  with_trash_rows(rows, items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects annotations on PNG attachments" {
  let rows = [
    trash_fixture_item("MARK2345", "annotation", { "parentItem": "FILE2345" }),
    trash_fixture_item("FILE2345", "attachment", {
      "linkMode": "imported_file",
      "contentType": "image/png",
      "deleted": true,
    }),
  ]
  with_trash_rows(rows, items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash follows changing deletion evidence across separate reads" {
  let book = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  let note = trash_fixture_item("NATE2345", "note", {
    "parentItem": "BAAK2345",
    "deleted": true,
  })
  let unmarked = trash_fixture_item("NATE2345", "note", {
    "parentItem": "BAAK2345",
    "deleted": 0,
  })
  let mut round = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      round += 1
      let rows = match round {
        1 => [note, book]
        2 => [unmarked, book]
        3 => []
        _ => fail("unexpected parent lookup or extra read")
      }
      send_trash_fixture(conn, rows, version=(10 + round).to_string())
    },
    (client, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let direct = items.list_trash().entries.filter(row => {
        row.item.key.0 == "NATE2345"
      })
      assert_true(direct is [{ source: Direct, .. }])
      let inherited = items.list_trash().entries.filter(row => {
        row.item.key.0 == "NATE2345"
      })
      assert_true(
        inherited is [{ source: Inherited(key), .. }] && key.0 == "BAAK2345",
      )
      let empty = items.list_trash()
      assert_true(empty.entries.is_empty())
      assert_eq(
        (empty.total, empty.next_start, empty.version.0),
        (0, None, 13L),
      )
    },
  )
}

///|
async test "Items::list_trash rejects a parent key on a type without a supported child relation" {
  let row = trash_fixture_item("BAAK2345", "unexpectedType", {
    "deleted": true,
    "parentItem": "NATE2345",
  })
  with_trash_rows([row], items => {
    let error = expect_failure(() => ignore(items.list_trash()))
    assert_true(error.reason is InvalidResponse)
  })
}
