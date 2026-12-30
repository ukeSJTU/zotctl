///|
test "map_csl never discards an author it cannot represent faithfully" {
  let mapped = @import.map_csl({
    "type": "book",
    "author": [{ "family": "First" }, { "family": "Second", "suffix": "Jr." }],
  })
  assert_true(mapped.write is None && mapped.issue is Some(UnmappedCslField))
}

///|
test "map_csl accepts ordinary Crossref CSL abbreviations, author order hints and redundant publication dates" {
  let mapped = @import.map_csl({
    "type": "article-journal",
    "title": "Fixture",
    "short-container-title": ["Fixture J"],
    "volume": 4,
    "issue": "2",
    "author": [
      {
        "given": "Ada",
        "family": "Example",
        "sequence": "first",
        "affiliation": [],
      },
    ],
    "issued": { "date-parts": [[2024, 2, 29]] },
    "published": { "date-parts": [[2024, 2, 29]] },
  })
  assert_true(mapped.ignored_service_metadata)
  assert_true(
    mapped.write
    is Some(
      {
        "journalAbbreviation": "Fixture J",
        "volume": "4",
        "date": "2024-02-29",
        "creators": [{ "lastName": "Example", .. }],
        ..
      },
    ),
  )
}

///|
test "map_csl fails malformed known fields even on unsupported types" {
  let rows : Array[Json] = [
    { "type": "dataset", "DOI": 42 },
    { "type": "book", "author": [{ "family": 42 }] },
    { "type": "book", "author": [{ "literal": "Test\u0000Name" }] },
    { "type": "book", "issued": { "date-parts": [["not a number"]] } },
    { "type": " " },
  ]
  for row in rows {
    let mapped = @import.map_csl(row)
    assert_true(mapped.write is None && mapped.issue is Some(InvalidRow))
  }
}

///|
test "map_csl warns while discarding only recognized service metadata" {
  let mapped = @import.map_csl({
    "type": "article-journal",
    "title": "Fixture",
    "indexed": { "date-time": "2020-01-01" },
    "member": "39",
    "source": "Crossref",
    "reference-count": 4,
    "reference": [{ "key": "reference" }],
    "link": [{ "URL": "https://example.invalid/secret" }],
    "license": [{ "URL": "https://example.invalid/license" }],
  })
  assert_true(mapped.ignored_service_metadata)
  assert_eq(
    mapped.write,
    Some({ "itemType": "journalArticle", "title": "Fixture" }),
  )
}

///|
test "map_csl declines lossy text arrays and does not expose unknown field names" {
  let source : Json = {
    "type": "article-journal",
    "title": ["One", "Two"],
    "secret-field-name": "secret-field-value",
  }
  let mapped = @import.map_csl(source)
  assert_true(mapped.write is None && mapped.issue is Some(UnmappedCslField))
  let unknown = @import.map_csl({
    "type": "article-journal",
    "title": "One",
    "secret-field-name": "secret-field-value",
  })
  assert_true(unknown.write is None && unknown.issue is Some(UnmappedCslField))
  let invalid = @import.map_csl({ "type": "article-journal", "title": 42 })
  assert_true(invalid.write is None && invalid.issue is Some(InvalidRow))
}

///|
test "map_csl preserves issued precision and refuses ranges or impossible days" {
  for
    (issued, date) in [
      ({ "date-parts": [[2020]] }, "2020"),
      ({ "date-parts": [[2020, 2]] }, "2020-02"),
      ({ "date-parts": [[2000, 2, 29]] }, "2000-02-29"),
    ] {
    let mapped = @import.map_csl({ "type": "book", "issued": issued })
    assert_true(
      mapped.write is Some({ "date": String(actual), .. }) && actual == date,
    )
  }
  for
    issued in [
      { "date-parts": [[2020], [2021]] },
      { "date-parts": [[1900, 2, 29]] },
    ] {
    let mapped = @import.map_csl({ "type": "book", "issued": issued })
    assert_true(mapped.write is None && mapped.issue is Some(UnmappedCslField))
  }
}

///|
test "map_csl keeps institutional and personal authors in order" {
  let mapped = @import.map_csl({
    "type": "book",
    "author": [
      { "literal": "Fixture Consortium" },
      { "given": "Ada", "family": "Example" },
      { "family": "Name" },
    ],
  })
  assert_true(
    mapped.write
    is Some(
      {
        "creators": [
          { "creatorType": "author", "name": "Fixture Consortium", .. },
          {
            "creatorType": "author",
            "firstName": "Ada",
            "lastName": "Example",
            ..
          },
          { "creatorType": "author", "lastName": "Name", .. },
        ],
        ..
      },
    ),
  )
}

///|
test "map_csl retains the applicable CSL text fields without trusting source identity" {
  let mapped = @import.map_csl({
    "type": "article-journal",
    "title": "Fixture",
    "DOI": "10.42/Paper",
    "page": "11–19",
    "volume": "4",
    "issue": "2",
    "ISSN": "1234-5678",
    "URL": "https://example.invalid/",
    "abstract": "Summary",
    "language": "en",
    "id": "wrong",
    "key": "AAAA2345",
    "version": 200,
  })
  assert_eq(
    mapped.write,
    Some({
      "itemType": "journalArticle",
      "title": "Fixture",
      "DOI": "10.42/Paper",
      "pages": "11–19",
      "volume": "4",
      "issue": "2",
      "ISSN": "1234-5678",
      "url": "https://example.invalid/",
      "abstractNote": "Summary",
      "language": "en",
    }),
  )
  let book = @import.map_csl({
    "type": "book",
    "publisher": "Fixture Press",
    "publisher-place": "City",
    "ISBN": "123",
  })
  assert_true(
    book.write
    is Some(
      { "publisher": "Fixture Press", "place": "City", "ISBN": "123", .. },
    ),
  )
}

///|
test "map_csl does not confuse a book container title with its series" {
  let book = @import.map_csl({
    "type": "book",
    "title": "Fixture book",
    "collection-title": "Fixture series",
  })
  assert_true(book.write is Some({ "series": "Fixture series", .. }))
  let contained = @import.map_csl({
    "type": "book",
    "title": "Fixture book",
    "container-title": "Fixture container",
  })
  assert_true(
    contained.write is None && contained.issue is Some(UnmappedCslField),
  )
}

///|
test "map_csl maps the four supported CSL types and their container fields" {
  for
    (source, kind, container) in [
      ("article-journal", "journalArticle", "publicationTitle"),
      ("chapter", "bookSection", "bookTitle"),
      ("paper-conference", "conferencePaper", "proceedingsTitle"),
    ] {
    let mapped = @import.map_csl({
      "type": Json::string(source),
      "container-title": "Fixture container",
      "title": "Fixture title",
    })
    guard mapped.write is Some(Object(fields)) else {
      fail("expected mapped CSL type")
    }
    assert_eq(fields["itemType"], Json::string(kind))
    assert_eq(fields[container], Json::string("Fixture container"))
  }
  let book = @import.map_csl({ "type": "book", "title": "Fixture book" })
  assert_true(book.write is Some({ "itemType": "book", .. }))
}
