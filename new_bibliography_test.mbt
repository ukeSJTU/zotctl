///|
test "journalArticle draft serializes explicit fields without a key" {
  let draft = @zotctl.NewItem::journal_article({
    "title": "Example",
    "volume": "12",
  })
  let expected : Json = {
    "itemType": "journalArticle",
    "title": "Example",
    "volume": "12",
  }
  assert_eq(draft.to_json(), expected)
}

///|
test "case maps base title to caseName" {
  let draft = @zotctl.NewItem::case({ "title": "Example v. Sample" })
  let expected : Json = { "itemType": "case", "caseName": "Example v. Sample" }
  assert_eq(draft.to_json(), expected)
}

///|
test "book normalizes single-line fields but preserves abstract body breaks" {
  let draft = @zotctl.NewItem::book({
    "title": "  A\r\n\nB  ",
    "abstractNote": " \nFirst\r\nSecond\n ",
  })
  let expected : Json = {
    "itemType": "book",
    "title": "A B",
    "abstractNote": "First\r\nSecond",
  }
  assert_eq(draft.to_json(), expected)
}

///|
test "accessDate accepts only Gregorian dates and UTC seconds" {
  for date in ["2024-02-29", "2000-02-29T23:59:59Z"] {
    assert_true(
      @zotctl.NewItem::book({ "accessDate": date }).to_json()
      is { "accessDate": String(actual), .. } &&
      actual == date,
    )
  }
  for
    date in [
      "1900-02-29", "2024-02-30", "0000-01-01", "2024-01-01T24:00:00Z", "2024-01-01T00:00:60Z",
      "2024-01-01T00:00:00+00:00", "2024-01-01 00:00:00", "２０２４-01-01",
    ] {
    try @zotctl.NewItem::book({ "accessDate": date }) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("invalid accessDate accepted")
    }
  }
}

///|
test "bibliography creators retain order and enforce type-specific roles and name forms" {
  let author : Json = {
    "creatorType": "author",
    "lastName": "Writer",
    "firstName": "Alex",
  }
  let editor : Json = { "creatorType": "editor", "name": "Example Lab" }
  let draft = @zotctl.NewItem::journal_article({ "creators": [author, editor] })
  assert_eq(draft.to_json(), {
    "itemType": "journalArticle",
    "creators": [author, editor],
  })
  for
    creator in [
      { "creatorType": "inventor", "lastName": "Writer" },
      { "creatorType": "Author", "lastName": "Writer" },
      { "creatorType": "author", "name": "Lab", "lastName": "Writer" },
      { "creatorType": "author", "lastName": " " },
      { "creatorType": "author", "firstName": "Alex" },
    ] {
    try @zotctl.NewItem::journal_article({ "creators": [creator] }) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("invalid creator accepted")
    }
  }
}

///|
test "bibliography tags keep optional type and reject duplicate names" {
  let draft = @zotctl.NewItem::book({
    "title": "Example",
    "tags": [{ "tag": " alpha " }, { "tag": "beta", "type": 1 }],
  })
  assert_eq(draft.to_json(), {
    "itemType": "book",
    "title": "Example",
    "tags": [{ "tag": "alpha" }, { "tag": "beta", "type": 1 }],
  })
  let invalid : Array[Json] = [
    [{ "tag": "alpha" }, { "tag": " alpha ", "type": 1 }],
    [{ "tag": "alpha", "type": 2 }],
    [{ "tag": "" }],
    [{ "tag": "alpha", "unknown": 0 }],
  ]
  for tags in invalid {
    try @zotctl.NewItem::book({ "title": "Example", "tags": tags }) catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("invalid tags accepted")
    }
  }
}

///|
test "bibliography collection keys are immutable and distinct" {
  let keys : Array[Json] = ["ABCD2345", "EFGH5678"]
  let draft = @zotctl.NewItem::book({
    "title": "Example",
    "collections": Json::array(keys),
  })
  keys[0] = "QRST2345"
  guard draft.to_json() is { "collections": Array(copy), .. } else {
    fail("missing collection snapshot")
  }
  copy[0] = "QRST2345"
  assert_eq(draft.to_json(), {
    "itemType": "book",
    "title": "Example",
    "collections": ["ABCD2345", "EFGH5678"],
  })
  let invalid : Array[Json] = [["ABCD2345", "ABCD2345"], ["not-a-key"], [7]]
  for collections in invalid {
    try
      @zotctl.NewItem::book({ "title": "Example", "collections": collections })
    catch {
      @zotctl.ClientError(f) => assert_true(f.reason is InputError)
    } noraise {
      _ => fail("invalid collection accepted")
    }
  }
}
