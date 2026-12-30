///|
fn duplicate_row(
  key : String,
  data : Json,
  group~ : Bool = false,
  user_id~ : Int32 = 17,
) -> Json {
  let library : Json = if group {
    { "type": "group", "id": 7 }
  } else {
    { "type": "user", "id": Json::number(user_id.to_double()) }
  }
  { "key": Json::string(key), "version": 1, "library": library, "data": data }
}

///|
async fn with_duplicate_pages(
  pages : Array[(String, String, Array[Json])],
  check : async (@sdk.Client, Array[String]) -> Unit,
  schema? : Json,
  schema_version~ : String = "44",
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let paths = []
  let mut page_index = 0
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, conn) => {
        assert_true(request.meth is Get)
        assert_eq(conn.read_all(), b"")
        for
          header in [
            "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
          ] {
          assert_true(request.headers.get(header) is None)
        }
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": schema_version,
          "Zotero-Server-ID": "duplicates-sdk",
        }
        if request.path == "/api/" {
          conn.send_response(200, "Fixture", extra_headers=headers)
        } else {
          assert_eq(
            request.headers.get("Zotero-Server-ID"),
            Some("duplicates-sdk"),
          )
          paths.push(request.path)
          if request.path == "/api/schema" {
            guard schema is Some(doc) else { fail("unexpected Schema request") }
            conn.send_response(200, "Fixture", extra_headers=headers)
            conn.text.write(doc.stringify())
          } else {
            guard pages.get(page_index) is Some((version, total, rows)) else {
              fail("unexpected resource request")
            }
            page_index += 1
            headers["Last-Modified-Version"] = version
            headers["Total-Results"] = total
            conn.send_response(200, "Fixture", extra_headers=headers)
            conn.text.write(Json::array(rows).stringify())
          }
        }
        conn.end_response()
      })
    })
    check(
      @sdk.Client::new(base_url="http://\{server.local_addr()}/api/"),
      paths,
    )
  })
}

///|
async test "MatchInput::from_bibliography uses the first author only, not other roles or later names" {
  let rows = [
    duplicate_row("AAAA2345", {
      "itemType": "book",
      "title": "Example",
      "date": "Autumn 2024",
      "creators": [
        { "creatorType": "editor", "lastName": "No" },
        { "creatorType": "author", "firstName": "A.", "lastName": " Example " },
        { "creatorType": "author", "lastName": "Later" },
      ],
    }),
    duplicate_row("BBBB2345", {
      "itemType": "book",
      "title": "example",
      "date": "2024",
      "creators": [{ "creatorType": "author", "name": "EXAMPLE" }],
    }),
    duplicate_row("CCCC2345", {
      "itemType": "book",
      "title": "example",
      "date": "2024",
      "creators": [
        { "creatorType": "author", "lastName": " " },
        { "creatorType": "author", "lastName": "Example" },
      ],
    }),
    duplicate_row("DDDD2345", {
      "itemType": "book",
      "title": "example",
      "date": "2024",
      "creators": [
        { "creatorType": "translator", "lastName": "Example" },
        { "creatorType": "editor", "name": "Example" },
      ],
    }),
  ]
  with_duplicate_pages([("9", "4", rows)], (client, _) => {
    let page = client.personal_library().items().list()
    let inputs = page.entries.map(item => {
      guard item.data is Bibliography(data) else {
        fail("expected bibliography")
      }
      @duplicates.MatchInput::from_bibliography(data)
    })
    assert_true(
      @duplicates.find_matches(inputs)
      is [{ first: 0, second: 1, kind: MetadataCandidate, }],
    )
  })
}

///|
async test "check_library reports each group key and sorted partners with pairwise reasons across pages" {
  let special = duplicate_row(
    "ZZZZ2345",
    {
      "itemType": "case",
      "caseName": "Synthetic case",
      "dateDecided": "2024",
      "creators": [{ "creatorType": "author", "lastName": "Lee" }],
      "DOI": "10.42/CASE",
    },
    group=true,
  )
  let same_doi = duplicate_row(
    "MMMM2345",
    { "itemType": "book", "DOI": "https://doi.org/10.42/case" },
    group=true,
  )
  let candidate = duplicate_row(
    "AAAA2345",
    {
      "itemType": "case",
      "caseName": "Synthetic case",
      "dateDecided": "2024",
      "creators": [{ "creatorType": "author", "name": "Lee" }],
    },
    group=true,
  )
  with_duplicate_pages(
    [("9", "3", [special]), ("9", "3", [same_doi, candidate])],
    (client, paths) => {
      let report = @duplicates.check_library(
        client.group_library(@sdk.GroupId::parse("7")),
      )
      assert_true(report.library is Group(id) && id.0 == 7L)
      assert_eq(report.user_id, None)
      assert_eq(report.version.0, 9L)
      assert_eq(report.server_id.0, "duplicates-sdk")
      assert_eq(report.entries.map(row => row.key.0), [
        "AAAA2345", "MMMM2345", "ZZZZ2345",
      ])
      assert_true(
        report.entries[0].partners is [{ key: _, kind: MetadataCandidate, }],
      )
      assert_eq(report.entries[0].partners[0].key.0, "ZZZZ2345")
      assert_true(report.entries[1].partners is [{ key: _, kind: ExactDoi, }])
      assert_eq(report.entries[1].partners[0].key.0, "ZZZZ2345")
      assert_true(
        report.entries[2].partners
        is [{ key: _, kind: MetadataCandidate, }, { key: _, kind: ExactDoi, }],
      )
      assert_eq(report.entries[2].partners.map(partner => partner.key.0), [
        "AAAA2345", "MMMM2345",
      ])
      assert_eq(paths.length(), 2)
      assert_true(
        paths.iter().all(path => path.has_prefix("/api/groups/7/items?")),
      )
    },
  )
}

///|
async test "check_library returns an empty personal report with no invented account" {
  with_duplicate_pages([("9", "0", [])], (client, paths) => {
    let report = @duplicates.check_library(client.personal_library())
    assert_true(report.library is Personal)
    assert_true(report.user_id is None)
    assert_true(report.entries.is_empty())
    assert_eq(report.version.0, 9L)
    assert_eq(report.server_id.0, "duplicates-sdk")
    assert_true(paths is [path] && path.has_prefix("/api/users/0/items?"))
  })
}
