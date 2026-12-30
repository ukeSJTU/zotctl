///|
async test "Items::list_trash rejects a non-protocol direct deletion flag" {
  let row = trash_fixture_item("BAAK2345", "book", { "deleted": "true" })
  with_trash_rows([row], items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash accepts exact numeric equivalents of deletion flags zero and one" {
  for
    (direct, inherited) in [
      ("1.0", "0e0"),
      ("10e-1", "-0.00E+3"),
      ("0.01E2", "0.0"),
    ] {
    let body =
      $|[{"key":"BAAK2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"book","deleted":\{direct}}},{"key":"NATE2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"note","parentItem":"BAAK2345","deleted":\{inherited}}}]
    guard @json.parse(body, preserve_number_repr=true) is Array(rows) else {
      fail("expected fixture array")
    }
    assert_true(Json::array(rows).stringify().contains("\"deleted\":" + direct))
    assert_true(
      Json::array(rows).stringify().contains("\"deleted\":" + inherited),
    )
    with_trash_rows(rows, items => {
      let page = items.list_trash()
      assert_true(
        page.entries
        is [{ source: Direct, .. }, { source: Inherited(parent), .. }] &&
        parent.0 == "BAAK2345",
      )
    })
  }
}

///|
async test "Items::list_trash rejects a rounded numeric deletion flag as parent evidence" {
  let body =
    #|[{"key":"BAAK2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"book","deleted":1.00000000000000001}},{"key":"NATE2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"note","parentItem":"BAAK2345"}}]
  let rows = @json.parse(body, preserve_number_repr=true)
  guard rows is Array(rows) else { fail("expected fixture array") }
  assert_true(Json::array(rows).stringify().contains("1.00000000000000001"))
  with_trash_rows(rows, items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects an underflowing numeric deletion flag on an inherited child" {
  let body =
    #|[{"key":"BAAK2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"book","deleted":1}},{"key":"NATE2345","version":7,"library":{"type":"group","id":7},"data":{"itemType":"note","parentItem":"BAAK2345","deleted":1e-9999}}]
  guard @json.parse(body, preserve_number_repr=true) is Array(rows) else {
    fail("expected fixture array")
  }
  assert_true(Json::array(rows).stringify().contains("1e-9999"))
  with_trash_rows(rows, items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects explicit invalid attachment link modes as inheritance evidence" {
  let book = trash_fixture_item("BAAK2345", "book", { "deleted": true })
  for mode in [Json::null(), Json::string("unknown_mode")] {
    let attachment = trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "BAAK2345",
      "linkMode": mode,
    })
    with_trash_rows([attachment, book], items => {
      assert_true(
        expect_failure(() => ignore(items.list_trash())).reason
        is InvalidResponse,
      )
    })
  }
}

///|
async test "Items::list_trash accepts an independently deleted annotation without reading its absent parent" {
  let row = trash_fixture_item("MARK2345", "annotation", {
    "deleted": true,
    "parentItem": "FILE2345",
  })
  with_trash_rows([row], items => {
    let page = items.list_trash()
    assert_true(page.entries is [{ source: Direct, .. }])
  })
}

///|
async test "Items::list_trash rejects a non-direct child with missing ancestry" {
  let row = trash_fixture_item("NATE2345", "note", {
    "parentItem": "BAAK2345",
    "deleted": false,
  })
  with_trash_rows([row], items => {
    let error = expect_failure(() => ignore(items.list_trash()))
    assert_true(error.reason is InvalidResponse)
  })
}

///|
async test "Items::list_trash rejects an embedded image whose note only inherits trash" {
  let rows = [
    trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "NATE2345",
      "linkMode": "embedded_image",
    }),
    trash_fixture_item("NATE2345", "note", { "parentItem": "BAAK2345" }),
    trash_fixture_item("BAAK2345", "book", { "deleted": true }),
  ]
  with_trash_rows(rows, items => {
    let f = expect_failure(() => ignore(items.list_trash()))
    assert_true(f.reason is InvalidResponse)
  })
}

///|
async test "Items::list_trash rejects annotations under a PNG embedded in a note" {
  let rows = [
    trash_fixture_item("MARK2345", "annotation", {
      "parentItem": "FILE2345",
      "deleted": true,
    }),
    trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "NATE2345",
      "linkMode": "embedded_image",
      "contentType": "image/png",
    }),
    trash_fixture_item("NATE2345", "note", { "deleted": true }),
  ]
  with_trash_rows(rows, items => {
    let failure = expect_failure(() => ignore(items.list_trash()))
    assert_true(failure.reason is InvalidResponse)
  })
}

///|
async test "Items::list_trash refuses a parent from another group in the returned rows" {
  let rows = [
    trash_fixture_item("NATE2345", "note", { "parentItem": "BAAK2345" }),
    trash_fixture_item("BAAK2345", "book", { "deleted": true }, library_id=8),
  ]
  with_trash_rows(rows, items => {
    assert_true(
      expect_failure(() => ignore(items.list_trash())).reason is InvalidResponse,
    )
  })
}

///|
async test "Items::list_trash rejects cyclic child parent keys even if both rows are deleted" {
  let rows = [
    trash_fixture_item("NATE2345", "note", {
      "parentItem": "FILE2345",
      "deleted": true,
    }),
    trash_fixture_item("FILE2345", "attachment", {
      "parentItem": "NATE2345",
      "deleted": true,
      "linkMode": "embedded_image",
    }),
  ]
  with_trash_rows(rows, items => {
    let error = expect_failure(() => ignore(items.list_trash()))
    assert_true(error.reason is InvalidResponse)
  })
}
