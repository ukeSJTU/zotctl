///|
async test "scan_library_check counts direct file records without a schema request" {
  let rows = [
    scan_row("ATTA2345", {
      "itemType": "attachment",
      "linkMode": "linked_file",
      "parentItem": "AAAA2345",
    }),
    scan_row("AAAA2345", { "itemType": "book" }),
    scan_row("BBBB2345", { "itemType": "book" }),
  ]
  with_bibliography_pages([("9", "3", rows, Map([]))], (client, paths) => {
    let scan = client.personal_library().items().scan_library_check(files=true)
    assert_eq(scan.items.entries.length(), 2)
    assert_true(scan.file_parents.contains("AAAA2345"))
    assert_false(scan.file_parents.contains("BBBB2345"))
    assert_eq(paths.length(), 1)
  })
}

///|
async test "scan_library_check accepts all three file link modes across pages" {
  let rows = [
    scan_row("ATTA2345", {
      "itemType": "attachment",
      "linkMode": "imported_file",
      "parentItem": "AAAA2345",
    }),
    scan_row("ATTB2345", {
      "itemType": "attachment",
      "linkMode": "imported_url",
      "parentItem": "BBBB2345",
    }),
    scan_row("ATTC2345", {
      "itemType": "attachment",
      "linkMode": "linked_file",
      "parentItem": "CCCC2345",
    }),
    scan_row("AAAA2345", { "itemType": "book" }),
    scan_row("BBBB2345", { "itemType": "book" }),
    scan_row("CCCC2345", { "itemType": "book" }),
  ]
  with_bibliography_pages(
    [
      ("9", "6", rows[:3].to_owned(), Map([])),
      ("9", "6", rows[3:].to_owned(), Map([])),
    ],
    (client, paths) => {
      let result = client
        .personal_library()
        .items()
        .scan_library_check(files=true)
      assert_eq(result.file_parents.length(), 3)
      assert_eq(paths.length(), 2)
    },
  )
}

///|
async test "scan_library_check ignores links, standalone files, embedded images and trash" {
  let rows = [
    scan_row("AAAA2345", { "itemType": "book" }),
    scan_row("ATTA2345", {
      "itemType": "attachment",
      "linkMode": "linked_url",
      "parentItem": "AAAA2345",
    }),
    scan_row("ATTB2345", {
      "itemType": "attachment",
      "linkMode": "imported_url",
    }),
    scan_row("ATTC2345", {
      "itemType": "attachment",
      "linkMode": "imported_file",
      "parentItem": "AAAA2345",
      "deleted": true,
    }),
    scan_row("NATA2345", { "itemType": "note", "parentItem": "AAAA2345" }),
    scan_row("ATTD2345", {
      "itemType": "attachment",
      "linkMode": "embedded_image",
      "parentItem": "NATA2345",
    }),
  ]
  with_bibliography_pages([("9", "6", rows, Map([]))], (client, _) => {
    let result = client
      .personal_library()
      .items()
      .scan_library_check(files=true)
    assert_eq(result.items.entries.length(), 1)
    assert_true(result.file_parents.is_empty())
  })
}

///|
async test "scan_library_check rejects missing or unknown active attachment link modes only for file checks" {
  let rows = [scan_row("AAAA2345", { "itemType": "book" })]
  let invalid_modes : Array[Json] = [
    { "itemType": "attachment", "parentItem": "AAAA2345" },
    {
      "itemType": "attachment",
      "parentItem": "AAAA2345",
      "linkMode": "future_unknown",
    },
    { "itemType": "attachment", "parentItem": "AAAA2345", "linkMode": 3 },
  ]
  for data in invalid_modes {
    let rows = [rows[0], scan_row("ATTA2345", data)]
    with_bibliography_pages(
      [("9", "2", rows, Map([])), ("9", "2", rows, Map([]))],
      (client, _) => {
        let items = client.personal_library().items()
        assert_eq(items.scan_active_bibliography().entries.length(), 1)
        let failure = expect_failure(() => {
          ignore(items.scan_library_check(files=true))
        })
        assert_true(failure.reason is InvalidResponse)
      },
    )
  }
}

///|
async test "scan_library_check rejects malformed attachment parent keys" {
  let rows = [
    scan_row("ATTA2345", {
      "itemType": "attachment",
      "linkMode": "linked_file",
      "parentItem": "bad",
    }),
  ]
  with_bibliography_pages([("9", "1", rows, Map([]))], (client, _) => {
    let failure = expect_failure(() => {
      ignore(client.personal_library().items().scan_library_check(files=true))
    })
    assert_true(failure.reason is InvalidResponse)
  })
}

///|
async test "scan_library_check discards file evidence from a drifted scan" {
  let book = scan_row("AAAA2345", { "itemType": "book" })
  let attachment = scan_row("ATTA2345", {
    "itemType": "attachment",
    "linkMode": "linked_file",
    "parentItem": "AAAA2345",
  })
  with_bibliography_pages(
    [
      ("9", "2", [attachment], Map([])),
      ("10", "2", [book], Map([])),
      ("10", "1", [book], Map([])),
    ],
    (client, paths) => {
      let result = client
        .personal_library()
        .items()
        .scan_library_check(files=true)
      assert_eq(result.items.version.0, 10L)
      assert_eq(result.items.entries.length(), 1)
      assert_true(result.file_parents.is_empty())
      assert_eq(paths.length(), 3)
    },
  )
}

///|
async test "scan_library_check filters bibliographies without dropping their attachment rows" {
  let rows = [
    scan_row("ATTA2345", {
      "itemType": "attachment",
      "linkMode": "linked_file",
      "parentItem": "AAAA2345",
    }),
    scan_row("AAAA2345", { "itemType": "book" }),
    scan_row("BBBB2345", { "itemType": "journalArticle" }),
  ]
  with_bibliography_pages([("9", "3", rows, Map([]))], (client, _) => {
    let result = client
      .personal_library()
      .items()
      .scan_library_check(files=true, item_type="book")
    assert_true(result.items.entries is [{ key, .. }] && key.0 == "AAAA2345")
    assert_true(result.file_parents.contains("AAAA2345"))
  })
}

///|
async test "scan_library_check rejects unknown and nonbibliographic type inputs before requests" {
  with_groups((_, _) => fail("unexpected request"), (client, requests) => {
    for item_type in ["futureType", "note", "attachment", "annotation"] {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_library_check(item_type~))
      })
      assert_true(failure.reason is InputError)
    }
    assert_true(requests.is_empty())
  })
}

///|
async fn with_library_check_schema(
  types : Array[Json],
  pages : Array[(Int32, Int32, String?, Array[Json])],
  run : async (@zotctl.Client, Array[String]) -> Unit,
  version~ : Int32 = 44,
  schema_header? : String,
) -> Unit {
  let server = listen_loopback_http()
  let paths = []
  let mut page = 0
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        assert_true(req.meth is Get)
        assert_eq(conn.read_all(), b"")
        for
          h in [
            "Authorization", "Zotero-API-Key", "Zotero-Write-Token", "Cookie",
          ] {
          assert_true(req.headers.get(h) is None)
        }
        paths.push(req.path)
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Server-ID": "library-check",
          "Zotero-Schema-Version": version.to_string(),
        }
        let body : Json = match req.path {
          "/api/" => {}
          "/api/schema" => {
            assert_eq(
              req.headers.get("Zotero-Server-ID"),
              Some("library-check"),
            )
            if schema_header is Some(h) {
              headers["Zotero-Schema-Version"] = h
            }
            {
              "version": Json::number(version.to_double()),
              "itemTypes": Json::array(types),
            }
          }
          path if path.has_prefix("/api/users/0/items?") => {
            assert_eq(
              req.headers.get("Zotero-Server-ID"),
              Some("library-check"),
            )
            guard pages.get(page)
              is Some((library_version, total, schema_version, rows)) else {
              fail("unexpected page")
            }
            page += 1
            headers["Last-Modified-Version"] = library_version.to_string()
            headers["Total-Results"] = total.to_string()
            match schema_version {
              Some(h) => headers["Zotero-Schema-Version"] = h
              None => headers.remove("Zotero-Schema-Version")
            }
            Json::array(rows)
          }
          _ => fail("unexpected request")
        }
        conn.send_response(200, "Fixture", extra_headers=headers)
        conn.text.write(body.stringify())
        conn.end_response()
      })
    })
    run(
      @zotctl.Client::new(base_url="http://\{server.local_addr()}/api/"),
      paths,
    )
  })
}

///|
fn check_schema_type(item_type : String, fields : Array[Json]) -> Json {
  {
    "itemType": Json::string(item_type),
    "fields": Json::array(fields),
    "creatorTypes": [],
  }
}

///|
async test "scan_library_check finds absent DOI from schema for bibliographies only" {
  let rows = [
    scan_row("AAAA2345", {
      "itemType": "book",
      "extra": "DOI: 10.42/extra",
      "url": "https://doi.org/10.42/url",
    }),
    scan_row("BBBB2345", { "itemType": "note" }),
  ]
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "DOI" }])],
    [(9, 2, Some("44"), rows)],
    (client, paths) => {
      let result = client
        .personal_library()
        .items()
        .scan_library_check(doi=true)
      assert_eq(result.missing_doi.length(), 1)
      assert_true(result.missing_doi.contains("AAAA2345"))
      assert_eq(paths.length(), 3)
    },
  )
}

///|
async test "scan_library_check requires the discovery schema version on each item page" {
  let rows = [scan_row("AAAA2345", { "itemType": "book" })]
  for schema_header in [Some("45"), None, Some("44, 44")] {
    with_library_check_schema(
      [check_schema_type("book", [{ "field": "DOI" }])],
      [(9, 1, schema_header, rows)],
      (client, paths) => {
        let failure = expect_failure(() => {
          ignore(client.personal_library().items().scan_library_check(doi=true))
        })
        assert_true(failure.reason is InvalidResponse)
        assert_eq(paths.length(), 3)
      },
    )
  }
}

///|
async test "scan_library_check rejects a schema change on the retry scan" {
  let book = scan_row("AAAA2345", { "itemType": "book" })
  let second = scan_row("BBBB2345", { "itemType": "book" })
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "DOI" }])],
    [
      (9, 2, Some("44"), [book]),
      (10, 2, Some("44"), [second]),
      (10, 2, Some("45"), [book, second]),
    ],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths.length(), 5)
    },
  )
}

///|
async test "scan_library_check rejects missing DOI declarations in schema 44 and future schemas" {
  let rows = [scan_row("AAAA2345", { "itemType": "book" })]
  for version in [44, 45] {
    with_library_check_schema(
      [check_schema_type("book", [{ "field": "title" }])],
      [(9, 1, Some(version.to_string()), rows)],
      (client, _) => {
        let failure = expect_failure(() => {
          ignore(client.personal_library().items().scan_library_check(doi=true))
        })
        assert_true(failure.reason is InvalidResponse)
      },
      version~,
    )
  }
}

///|
async test "scan_library_check rejects a schema document from a different version" {
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "DOI" }])],
    [],
    (client, paths) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(paths, ["/api/", "/api/schema"])
    },
    schema_header="45",
  )
}

///|
async test "scan_library_check counts whitespace but not invalid nonempty DOI as missing" {
  let rows = [
    scan_row("AAAA2345", { "itemType": "book", "DOI": "\u{00A0}\t  " }),
    scan_row("BBBB2345", { "itemType": "book", "DOI": "not a DOI" }),
    scan_row("CCCC2345", { "itemType": "book", "DOI": "10.42/real" }),
  ]
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "DOI" }])],
    [(9, 3, Some("44"), rows)],
    (client, _) => {
      let result = client
        .personal_library()
        .items()
        .scan_library_check(doi=true)
      assert_true(result.missing_doi.contains("AAAA2345"))
      assert_eq(result.missing_doi.length(), 1)
    },
  )
}

///|
async test "scan_library_check honors a declared DOI baseField alias" {
  let rows = [
    scan_row("AAAA2345", { "itemType": "book", "bookDoi": "10.42/alias" }),
    scan_row("BBBB2345", { "itemType": "book", "bookDoi": " " }),
  ]
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "bookDoi", "baseField": "DOI" }])],
    [(9, 2, Some("45"), rows)],
    (client, _) => {
      let result = client
        .personal_library()
        .items()
        .scan_library_check(doi=true)
      assert_true(result.missing_doi.contains("BBBB2345"))
      assert_eq(result.missing_doi.length(), 1)
    },
    version=45,
  )
}

///|
async test "scan_library_check rejects conflicting DOI field declarations" {
  let rows = [scan_row("AAAA2345", { "itemType": "book" })]
  with_library_check_schema(
    [
      check_schema_type("book", [
        { "field": "DOI" },
        { "field": "bookDoi", "baseField": "DOI" },
      ]),
    ],
    [(9, 1, Some("44"), rows)],
    (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "scan_library_check rejects a DOI field declared as an alias of an unrelated base field" {
  let rows = [scan_row("AAAA2345", { "itemType": "book" })]
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "DOI", "baseField": "title" }])],
    [(9, 1, Some("44"), rows)],
    (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
    },
  )
}

///|
async test "scan_library_check rejects contradictory DOI values when a schema alias is present" {
  let rows = [
    scan_row("AAAA2345", {
      "itemType": "book",
      "DOI": "10.42/base",
      "bookDoi": "10.42/alias",
    }),
  ]
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "bookDoi", "baseField": "DOI" }])],
    [(9, 1, Some("45"), rows)],
    (client, _) => {
      let failure = expect_failure(() => {
        ignore(client.personal_library().items().scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
    },
    version=45,
  )
}

///|
async test "scan_library_check refuses unclassified active types declared by a newer schema for unfiltered DOI checks" {
  let unknown = scan_row("AAAA2345", { "itemType": "futureResearchOutput" })
  let rows = [unknown, scan_row("BBBB2345", { "itemType": "book" })]
  let types = [
    check_schema_type("book", [{ "field": "DOI" }]),
    check_schema_type("futureResearchOutput", [{ "field": "title" }]),
  ]
  with_library_check_schema(
    types,
    [
      (9, 2, Some("45"), rows),
      (9, 2, Some("45"), rows),
      (9, 2, Some("45"), rows),
    ],
    (client, paths) => {
      let items = client.personal_library().items()
      let failure = expect_failure(() => {
        ignore(items.scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(items.scan_active_bibliography().entries.map(e => e.key.0), [
        "BBBB2345",
      ])
      let filtered = items.scan_library_check(doi=true, item_type="book")
      assert_true(filtered.missing_doi.contains("BBBB2345"))
      assert_eq(paths.iter().filter(path => path == "/api/schema").count(), 1)
    },
    version=45,
  )
}

///|
async test "scan_library_check refuses unclassified active types missing from schema only for unfiltered DOI checks" {
  let unknown = scan_row("AAAA2345", { "itemType": "futureResearchOutput" })
  let deleted = scan_row("AAAA2345", {
    "itemType": "futureResearchOutput",
    "deleted": true,
  })
  let book = scan_row("BBBB2345", { "itemType": "book" })
  let rows = [book, unknown]
  with_library_check_schema(
    [check_schema_type("book", [{ "field": "DOI" }])],
    [
      (9, 2, Some("45"), rows),
      (9, 2, Some("45"), rows),
      (9, 2, Some("45"), rows),
      (9, 2, Some("45"), [book, deleted]),
    ],
    (client, _) => {
      let items = client.personal_library().items()
      let failure = expect_failure(() => {
        ignore(items.scan_library_check(doi=true))
      })
      assert_true(failure.reason is InvalidResponse)
      assert_eq(
        items.scan_active_bibliography().entries.map(item => item.key.0),
        ["BBBB2345"],
      )
      assert_true(
        items.scan_library_check(doi=true, item_type="book").missing_doi.contains(
          "BBBB2345",
        ),
      )
      assert_true(
        items.scan_library_check(doi=true).missing_doi.contains("BBBB2345"),
      )
    },
    version=45,
  )
}
