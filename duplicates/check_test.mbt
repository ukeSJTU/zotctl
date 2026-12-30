///|
async test "check_library_rules merges selected reasons and pair evidence in key order" {
  let fields : Json = { "itemType": "book", "DOI": "10.42/shared" }
  let rows = [
    duplicate_row("ZZZZ2345", fields, group=true),
    duplicate_row("AAAA2345", fields, group=true),
    duplicate_row(
      "ATTA2345",
      {
        "itemType": "attachment",
        "linkMode": "imported_file",
        "parentItem": "ZZZZ2345",
      },
      group=true,
    ),
  ]
  with_duplicate_pages([("9", "3", rows)], (client, paths) => {
    let group = @sdk.GroupId::parse("7")
    let report = @duplicates.check_library_rules(client.group_library(group), rules=[
      Duplicates,
      MissingAttachment,
    ])
    assert_true(report.library is Group(id) && id.0 == 7L)
    assert_eq(report.version.0, 9L)
    assert_eq(report.server_id.0, "duplicates-sdk")
    assert_true(report.user_id is None)
    assert_eq(report.entries.map(entry => entry.key.0), ["AAAA2345", "ZZZZ2345"])
    assert_true(report.entries[0].reasons is [Duplicates, MissingAttachment])
    assert_true(report.entries[1].reasons is [Duplicates])
    assert_true(
      report.entries[0].partners is [{ key, kind: ExactDoi, }] &&
      key.0 == "ZZZZ2345",
    )
    assert_eq(paths.length(), 1)
  })
}

///|
async test "check_library_rules combines the same key independently for personal and group libraries" {
  let fields : Json = {
    "itemType": "book",
    "title": "Same work",
    "date": "2024",
    "creators": [{ "creatorType": "author", "name": "Lee" }],
  }
  let with_doi : Json = {
    "itemType": "book",
    "title": "Same work",
    "date": "2024",
    "creators": [{ "creatorType": "author", "name": "Lee" }],
    "DOI": "10.42/provided",
  }
  let personal = duplicate_row("AAAA2345", fields, user_id=0)
  let peer = duplicate_row("BBBB2345", with_doi, user_id=0)
  let group_row = duplicate_row("AAAA2345", with_doi, group=true)
  let attachment = duplicate_row(
    "ATTA2345",
    {
      "itemType": "attachment",
      "parentItem": "AAAA2345",
      "linkMode": "imported_file",
    },
    group=true,
  )
  with_duplicate_pages(
    [("9", "2", [personal, peer]), ("10", "2", [group_row, attachment])],
    (client, paths) => {
      let result = @duplicates.check_library_rules(client.personal_library())
      assert_true(result.user_id is Some(0L))
      assert_eq(result.version.0, 9L)
      assert_true(
        result.entries[0].reasons is [Duplicates, MissingDoi, MissingAttachment],
      )
      assert_true(
        result.entries[0].partners is [{ key, kind: MetadataCandidate, }] &&
        key.0 == "BBBB2345",
      )
      let group = @duplicates.check_library_rules(
        client.group_library(@sdk.GroupId::parse("7")),
      )
      assert_true(group.user_id is None)
      assert_eq(group.version.0, 10L)
      assert_true(group.entries.is_empty())
      assert_eq(paths, [
        "/api/schema", "/api/users/0/items?start=0&limit=100&sort=dateModified&direction=desc",
        "/api/groups/7/items?start=0&limit=100&sort=dateModified&direction=desc",
      ])
    },
    schema={
      "version": 44,
      "itemTypes": [
        {
          "itemType": "book",
          "fields": [{ "field": "DOI" }],
          "creatorTypes": [],
        },
      ],
    },
  )
}

///|
test "check_library remains usable as a duplicate-only function value" {
  let check : async (@sdk.Library) -> @duplicates.DuplicateReport = @duplicates.check_library
  ignore(check)
}

///|
async test "check_library_rules uses mapped DOI for exact matches and rejects distinct DOI candidates" {
  let rows = [
    duplicate_row("AAAA2345", {
      "itemType": "book",
      "bookDoi": "https://doi.org/10.42/ALIAS",
    }),
    duplicate_row("BBBB2345", { "itemType": "book", "bookDoi": "10.42/alias" }),
    duplicate_row("CCCC2345", {
      "itemType": "book",
      "bookDoi": "10.42/different-one",
      "title": "Same work",
      "date": "2024",
      "creators": [{ "creatorType": "author", "name": "Lee" }],
    }),
    duplicate_row("DDDD2345", {
      "itemType": "book",
      "bookDoi": "10.42/different-two",
      "title": "Same work",
      "date": "2024",
      "creators": [{ "creatorType": "author", "name": "Lee" }],
    }),
  ]
  with_duplicate_pages(
    [("9", "4", rows), ("9", "4", rows)],
    (client, paths) => {
      let library = client.personal_library()
      let joined = @duplicates.check_library_rules(library, rules=[
        Duplicates,
        MissingDoi,
      ])
      assert_eq(joined.entries.map(e => e.key.0), ["AAAA2345", "BBBB2345"])
      assert_true(joined.entries[0].reasons is [Duplicates])
      assert_true(
        joined.entries[0].partners is [{ key, kind: ExactDoi, }] &&
        key.0 == "BBBB2345",
      )
      assert_true(
        joined.entries[1].partners is [{ key, kind: ExactDoi, }] &&
        key.0 == "AAAA2345",
      )
      let duplicate_only = @duplicates.check_library(library)
      assert_eq(duplicate_only.entries.map(e => e.key.0), [
        "CCCC2345", "DDDD2345",
      ])
      assert_true(
        duplicate_only.entries[0].partners is [{ kind: MetadataCandidate, .. }],
      )
      assert_eq(paths.iter().filter(path => path == "/api/schema").count(), 1)
    },
    schema={
      "version": 45,
      "itemTypes": [
        {
          "itemType": "book",
          "fields": [{ "field": "bookDoi", "baseField": "DOI" }],
          "creatorTypes": [],
        },
      ],
    },
    schema_version="45",
  )
}
