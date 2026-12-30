///|
async fn with_import_library(
  run : async (@sdk.Client, Array[String]) -> Unit,
  target_rows~ : Array[Json] = [],
  collections~ : Array[Json] = [],
  grant_key? : String,
  extra_types~ : Array[Json] = [],
  on_schema? : () -> Unit,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let requests = []
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, conn) => {
        requests.push(request.path)
        if request.path == "/api/local/authorize" && grant_key is Some(key) {
          assert_true(request.meth is Post)
          ignore(conn.read_all())
          conn.send_response(200, "Fixture authorization", extra_headers={
            "Zotero-Server-ID": "import-fixture",
          })
          conn.text.write(
            ({ "key": Json::string(key), "remember": false } : Json).stringify(),
          )
          conn.end_response()
          return
        }
        assert_true(request.meth is Get)
        assert_true(request.headers.get("Zotero-API-Key") is None)
        let versions : Map[String, Json] = Map([])
        for row in target_rows {
          guard row is { "key": String(key), "version": version, .. } else {
            fail("invalid fixture")
          }
          versions[key] = version
        }
        conn.send_response(200, "Fixture", extra_headers={
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": "44",
          "Zotero-Server-ID": "import-fixture",
          "Total-Results": (if request.path.has_prefix(
              "/api/groups/7/collections?",
            ) {
            collections.length()
          } else {
            target_rows.length()
          }).to_string(),
          "Last-Modified-Version": "5",
        })
        if request.path == "/api/schema" {
          if on_schema is Some(notify) {
            notify()
          }
          let book : Json = {
            "itemType": "book",
            "fields": [
              { "field": "title" },
              { "field": "DOI" },
              { "field": "date" },
            ],
            "creatorTypes": [{ "creatorType": "author" }],
          }
          let schema : Json = {
            "version": 44,
            "itemTypes": Json::array([book, ..extra_types]),
          }
          conn.text.write(schema.stringify())
        } else if request.path.has_suffix("&format=versions") {
          conn.text.write(Json::object(versions).stringify())
        } else if request.path.has_prefix("/api/groups/7/items?") {
          conn.text.write(Json::array(target_rows).stringify())
        } else if request.path.has_prefix("/api/groups/7/collections?") {
          conn.text.write(Json::array(collections).stringify())
        } else {
          assert_eq(request.path, "/api/")
        }
        conn.end_response()
      })
    })
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    run(client, requests)
  })
}

///|
async test "ImportPlan separates malformed CSL DOI types from invalid DOI strings" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[{\"type\":\"book\",\"DOI\":[\"10.42/wrong-shape\"]},{\"type\":\"book\",\"DOI\":\"10.42/x\\u0000\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        { action: Failed, issue: Some(InvalidRow), .. },
        { action: Review, issue: Some(InvalidDoi), .. },
      ],
    )
  })
}

///|
async test "ImportOperation reports the detected format of an empty batch" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(b"", format=DoiList)
    let report = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
      )
      .operation()
      .submit(() => fail("empty import must not authorize"))
    assert_true(report.format is DoiList && report.entries.is_empty())
  })
}

///|
async test "ImportPlan exposes resolved CSL separately from original rows and reports" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"{\"type\":\"book\",\"title\":\"Original\",\"DOI\":\"10.42/original\",\"indexed\":{\"date-time\":\"2024-02-29\"}}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.source_rows()
      is [{ "indexed": { "date-time": "2024-02-29", .. }, .. }],
    )
    assert_true(plan.resolved_csl(0) is None && plan.resolved_csl(-1) is None)
    assert_true(
      plan.entries()
      is [
        {
          action: Create,
          ignored_service_metadata: true,
          write: Some({ "indexed"? : None, .. }),
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan preserves first DOI resolution failure and later duplicate positions" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"10.42/.\nhttps://doi.org/10.42/%2E\n",
      format=DoiList,
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Failed,
          issue: Some(DoiResolutionFailed),
          resolution_failure: Some(
            { reason: UnsafeDoiPath, source: None, http_status: None, .. },
          ),
          ..
        },
        { action: Duplicate(0), key: None, .. },
      ],
    )
  })
}

///|
async test "ImportPlan checks the full library and joins DOI duplicates before looking up missing records" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse(
        b"10.42/.\nhttps://doi.org/10.42/%2E\n10.42/..\n\n",
        format=DoiList,
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
      )
      assert_true(
        plan.entries()
        is [
          {
            index: 0,
            action: Existing,
            candidates: [ExactLibraryCandidate(_, false)],
            ..
          },
          { index: 1, action: Duplicate(0), key: Some(_), .. },
          {
            index: 2,
            action: Review,
            candidates: [ExactLibraryCandidate(_, true)],
            ..
          },
          { index: 3, action: Failed, issue: Some(InvalidDoi), .. },
        ],
      )
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "DOI": "10.42/.",
        "collections": ["CCCC2345"],
      }),
      import_group_row("BBBB2345", {
        "itemType": "book",
        "DOI": "10.42/..",
        "deleted": true,
      }),
    ],
  )
}

///|
async test "ImportPlan uses the first independently stated year of an unmappable CSL literal date" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[{\"type\":\"book\",\"title\":\"Shared title\",\"author\":[{\"family\":\"Example\"}],\"issued\":{\"literal\":\"Winter 2024 through 2025\"}},{\"type\":\"book\",\"title\":\"Shared title\",\"author\":[{\"family\":\"Example\"}],\"issued\":{\"date-parts\":[[2024]]},\"DOI\":\"10.42/literal-date\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Review,
          issue: Some(MetadataMatches),
          write: None,
          candidates: [MetadataInputCandidate(1)],
          ..
        },
        {
          action: Review,
          issue: Some(MetadataMatches),
          write: None,
          candidates: [MetadataInputCandidate(0)],
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan uses a sole CSL array title as matching evidence without mapping the array" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[{\"type\":\"book\",\"title\":[\"Shared title\"],\"author\":[{\"family\":\"Example\"}],\"issued\":{\"date-parts\":[[2024]]}},{\"type\":\"book\",\"title\":\"Shared title\",\"author\":[{\"family\":\"Example\"}],\"issued\":{\"date-parts\":[[2024]]},\"DOI\":\"10.42/array-title\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Review,
          issue: Some(MetadataMatches),
          write: None,
          candidates: [MetadataInputCandidate(1)],
          ..
        },
        {
          action: Review,
          issue: Some(MetadataMatches),
          write: None,
          candidates: [MetadataInputCandidate(0)],
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan rejects malformed alternate CSL publication dates before exact DOI matching" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[{\"type\":\"book\",\"published-print\":{\"date-parts\":[[\"2024\"]]},\"DOI\":\"10.42/print\"},{\"type\":\"book\",\"title\":\"Good print\",\"DOI\":\"10.42/print\"},{\"type\":\"book\",\"published-online\":false,\"DOI\":\"10.42/online\"},{\"type\":\"book\",\"title\":\"Good online\",\"DOI\":\"10.42/online\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        { action: Failed, issue: Some(InvalidRow), .. },
        { action: Create, .. },
        { action: Failed, issue: Some(InvalidRow), .. },
        { action: Create, .. },
      ],
    )
  })
}

///|
async test "ImportPlan reserves exact DOI only for structurally valid CSL text arrays" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[{\"type\":\"book\",\"title\":[42],\"DOI\":\"10.42/a\"},{\"type\":\"book\",\"title\":\"Clean A\",\"DOI\":\"10.42/a\"},{\"type\":\"article-journal\",\"short-container-title\":[\"Bad\\u0000\"],\"DOI\":\"10.42/b\"},{\"type\":\"book\",\"title\":\"Clean B\",\"DOI\":\"10.42/b\"},{\"type\":\"book\",\"title\":[\"First\",\"Second\"],\"DOI\":\"10.42/c\"},{\"type\":\"book\",\"title\":\"Clean C\",\"DOI\":\"10.42/c\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        { action: Failed, issue: Some(InvalidRow), .. },
        { action: Create, .. },
        { action: Failed, issue: Some(InvalidRow), .. },
        { action: Create, .. },
        { action: Review, issue: Some(UnmappedCslField), .. },
        { action: Duplicate(4), .. },
      ],
    )
  })
}

///|
async test "ImportPlan keeps the first structured year of an unmappable CSL date range for matching" {
  with_import_library((client, _) => {
    for
      issued in [
        "{\"date-parts\":[[2024,2,1],[2024,2,29]]}", "{\"date-parts\":[[2024,12,1],[2025,1,1]]}",
      ] {
      let source =
        $|[{"type":"book","title":"Shared title","author":[{"family":"Example"}],"issued":\{issued}},{"type":"book","title":"Shared title","author":[{"family":"Example"}],"issued":{"date-parts":[[2024]]},"DOI":"10.42/new"}]
      let input = @import.ImportInput::parse(@utf8.encode(source))
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
      )
      assert_true(
        plan.entries()
        is [
          {
            action: Review,
            issue: Some(MetadataMatches),
            write: None,
            candidates: [MetadataInputCandidate(1)],
            ..
          },
          {
            action: Review,
            issue: Some(MetadataMatches),
            write: None,
            candidates: [MetadataInputCandidate(0)],
            ..
          },
        ],
      )
    }
  })
}

///|
async test "ImportPlan records pairwise CSL metadata even when a row cannot be mapped" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[{\"type\":\"book\",\"title\":\"Fixture Title\",\"author\":[{\"literal\":\"Fixture Consortium\"}],\"issued\":{\"date-parts\":[[2020]]}},{\"type\":\"dataset\",\"title\":\"Fixture Title\",\"author\":[{\"literal\":\"Fixture Consortium\"}],\"issued\":{\"date-parts\":[[2020]]}}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Review,
          issue: Some(MetadataMatches),
          candidates: [MetadataInputCandidate(1)],
          ..
        },
        {
          action: Review,
          issue: Some(MetadataMatches),
          candidates: [MetadataInputCandidate(0)],
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan prioritizes exact CSL DOI decisions before conversion losses" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse(
        b"[{\"type\":\"dataset\",\"DOI\":\"10.42/Same\"},{\"type\":\"book\",\"title\":\"Later\",\"DOI\":\"10.42/same\"},{\"type\":\"dataset\",\"DOI\":\"10.42/existing\"},{\"type\":\"book\",\"DOI\":\"not-a-doi\"}]",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
      )
      assert_true(
        plan.entries()
        is [
          { action: Review, issue: Some(UnsupportedType), .. },
          { action: Duplicate(0), .. },
          { action: Existing, .. },
          { action: Review, issue: Some(InvalidDoi), .. },
        ],
      )
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "DOI": "10.42/existing",
      }),
    ],
  )
}

///|
async test "ImportPlan prepares offline CSL against the target schema with original row positions" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse(
      b"[null,{\"type\":\"book\",\"title\":\"Offline\",\"DOI\":\"10.42/offline\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries()
      is [
        { index: 0, action: Failed, issue: Some(InvalidRow), .. },
        {
          index: 1,
          action: Create,
          write: Some(
            {
              "itemType": "book",
              "DOI": "10.42/offline",
              "title": "Offline",
              ..
            },
          ),
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan reserves the first DOI for an unmappable type and does not substitute later input" {
  with_import_library((client, _) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"futureType\",\"DOI\":\"10.42/Same\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"doi:10.42/same\"}]",
    )
    let plan = @import.plan_import(library, input)
    assert_true(
      plan.entries()
      is [
        { index: 0, action: Review, .. },
        { index: 1, action: Duplicate(0), .. },
      ],
    )
  })
}

///|
async test "ImportPlan rejects protected fields before using a row for duplicate evidence" {
  with_import_library((client, _) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"futureType\",\"parentItem\":\"AAAA2345\",\"DOI\":\"10.42/same\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/same\"}]",
    )
    let plan = @import.plan_import(library, input)
    assert_true(
      plan.entries()
      is [{ index: 0, action: Failed, .. }, { index: 1, action: Create, .. }],
    )
  })
}

///|
async test "ImportPlan leaves a missing-title first DOI in Review and retains its duplicate association" {
  with_import_library((client, _) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"book\",\"DOI\":\"10.42/same\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/same\"}]",
    )
    let plan = @import.plan_import(library, input)
    assert_true(
      plan.entries()
      is [
        { index: 0, action: Review, .. },
        { index: 1, action: Duplicate(0), .. },
      ],
    )
  })
}

///|
fn import_group_row(key : String, data : Json) -> Json {
  {
    "key": Json::string(key),
    "version": 1,
    "library": { "type": "group", "id": 7 },
    "data": data,
  }
}

///|
async test "ImportPlan exact DOI evidence includes both active and recycled hits" {
  with_import_library(
    (client, _) => {
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let input = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"doi:10.42/same\"}",
      )
      let plan = @import.plan_import(library, input)
      guard plan.entries() is [{ action: Review, candidates, .. }] else {
        fail("expected review evidence")
      }
      assert_eq(
        candidates.map(candidate => {
          guard candidate is ExactLibraryCandidate(key, recycled) else {
            fail("expected exact library candidate")
          }
          (key.0, recycled)
        }),
        [("AAAA2345", false), ("BBBB2345", true)],
      )
    },
    target_rows=[
      import_group_row("BBBB2345", {
        "itemType": "book",
        "DOI": "10.42/Same",
        "deleted": true,
      }),
      import_group_row("AAAA2345", {
        "itemType": "book",
        "DOI": "10.42/same",
        "collections": ["CCCC2345"],
      }),
    ],
  )
}

///|
async test "ImportPlan associates later duplicates with the existing key even when the first input lacks a title" {
  with_import_library(
    (client, _) => {
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"DOI\":\"10.42/same\"},{\"itemType\":\"book\",\"DOI\":\"10.42/SAME\"}]",
      )
      let plan = @import.plan_import(library, input)
      guard plan.entries()
        is [
          { action: Existing, key: Some(existing), write: None, .. },
          { action: Duplicate(0), key: Some(associated), write: None, .. },
        ] else {
        fail("expected single existing key and its association")
      }
      assert_eq(existing.0, "AAAA2345")
      assert_eq(associated.0, "AAAA2345")
    },
    target_rows=[
      import_group_row("AAAA2345", { "itemType": "book", "DOI": "10.42/same" }),
    ],
  )
}

///|
async test "ImportOperation does not call its credential provider for a plan with no writes" {
  with_import_library(
    (client, requests) => {
      let input = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"DOI\":\"10.42/same\"}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
      )
      let reads = requests.length()
      let result = plan
        .operation()
        .submit(() => fail("unexpected authorization"))
      assert_eq(requests.length(), reads)
      assert_true(
        result.entries
        is [{ entry: { action: Existing, .. }, write_result: None, .. }],
      )
    },
    target_rows=[
      import_group_row("AAAA2345", { "itemType": "book", "DOI": "10.42/same" }),
    ],
  )
}

///|
async test "ImportPlan records pairwise metadata evidence from both input and recycled library rows" {
  with_import_library(
    (client, _) => {
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\" Shared  Title \",\"date\":\"May 2020\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Example\"}]},{\"itemType\":\"book\",\"title\":\"shared title\",\"date\":\"2020\",\"DOI\":\"10.42/input\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"example\"}]}]",
      )
      let plan = @import.plan_import(library, input)
      guard plan.entries()
        is [
          {
            action: Review,
            candidates: [
              MetadataInputCandidate(1),
              MetadataLibraryCandidate(key, true),
            ],
            ..
          },
          { action: Review, candidates: [MetadataInputCandidate(0)], .. },
        ] else {
        fail("expected distinct pairwise evidence without transitive grouping")
      }
      assert_eq(key.0, "AAAA2345")
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "deleted": true,
        "title": "Shared Title",
        "date": "2020",
        "DOI": "10.42/target",
        "creators": [{ "creatorType": "author", "lastName": "Example" }],
      }),
    ],
  )
}

///|
async test "ImportPlan reviews DOI-less input without the first author and year" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Incomplete\"}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(plan.entries() is [{ action: Review, write: None, .. }])
  })
}

///|
async test "ImportPlan does not let an empty title block exact DOI lookup" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"DOI\":\"10.42/same\",\"title\":\"  \"}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
      )
      assert_true(plan.entries() is [{ action: Existing, write: None, .. }])
    },
    target_rows=[
      import_group_row("AAAA2345", { "itemType": "book", "DOI": "10.42/same" }),
    ],
  )
}

///|
async test "ImportPlan appends literal tags without replacing a matching existing tag type" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/tags\",\"tags\":[{\"tag\":\"C++\",\"type\":1}]}",
    )
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let plan = @import.plan_import(library, input, tags=["C++", "||", "||"])
    assert_true(
      plan.entries()
      is [
        {
          write: Some(
            {
              "tags": [
                { "tag": String("C++"), "type": Number(1, ..), .. },
                { "tag": String("||"), .. },
              ],
              ..
            },
          ),
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan does not downgrade an unavailable input collection to a library-wide create" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"book\",\"title\":\"Invalid\",\"DOI\":\"10.42/same\",\"collections\":[\"AAAA2345\"]},{\"itemType\":\"book\",\"title\":\"Valid\",\"DOI\":\"10.42/same\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries() is [{ action: Failed, .. }, { action: Create, .. }],
    )
  })
}

///|
async test "ImportOperation suppresses an existing key that collides with a known credential" {
  with_import_library(
    (client, requests) => {
      let source = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"Existing\",\"DOI\":\"10.42/existing\"},{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"}]",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        source,
      )
      let result = plan
        .operation()
        .submit(() => Some(client.authorize("Test import")))
      assert_true(
        result.entries[0].entry.key is None &&
        result.entries[0].entry.candidates.is_empty(),
      )
      assert_false(requests.contains("/api/groups/7/items"))
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "DOI": "10.42/existing",
      }),
    ],
    grant_key="AAAA2345",
  )
}

///|
async test "ImportPlan validates field shape before reserving a DOI even for unmapped types" {
  with_import_library((client, _) => {
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"futureType\",\"futureField\":{\"nested\":true},\"DOI\":\"10.42/same\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/same\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
    )
    assert_true(
      plan.entries() is [{ action: Failed, .. }, { action: Create, .. }],
    )
  })
}

///|
async test "ImportPlan explains an invalid nonempty DOI separately from insufficient metadata" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"not a DOI\"},{\"itemType\":\"book\",\"title\":\"No Date or Author\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
    )
    assert_true(
      plan.entries()
      is [
        { action: Review, issue: Some(InvalidDoi), .. },
        { action: Review, issue: Some(IncompleteMetadata), .. },
      ],
    )
  })
}

///|
async test "ImportPlan does not create or NFC-merge a decomposed DOI against its stored composed spelling" {
  with_import_library(
    (client, requests) => {
      let source = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"Unstable\",\"DOI\":\"10.42/e\\u0301\"},{\"itemType\":\"book\",\"title\":\"Second\",\"DOI\":\"10.42/e\\u0301\"}]",
      )
      let library = client.group_library(@sdk.GroupId::parse("7"))
      for _ in 0..<2 {
        let plan = @import.plan_import(library, source)
        assert_true(
          plan.entries()
          is [
            {
              action: Review,
              issue: Some(UnstableDoi),
              write: None,
              candidates: [],
              ..
            },
            { action: Duplicate(0), key: None, .. },
          ],
        )
        ignore(
          plan.operation().submit(() => fail("unstable DOI must not authorize")),
        )
      }
      assert_false(requests.contains("/api/groups/7/items"))
    },
    target_rows=[
      import_group_row("AAAA2345", { "itemType": "book", "DOI": "10.42/é" }),
    ],
  )
}

///|
async test "ImportPlan allows ASCII DOI URLs with percent escape sequences in the actual write field" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Stable\",\"DOI\":\"https://doi.org/10.42/%65%CC%81\"}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Create,
          write: Some({ "DOI": "https://doi.org/10.42/%65%CC%81", .. }),
          ..
        },
      ],
    )
  })
}

///|
async test "ImportPlan still skips an exact stored non-ASCII DOI without attempting a write" {
  with_import_library(
    (client, _) => {
      let source = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"DOI\":\"10.42/\\u00e9\"}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        source,
      )
      let result = plan
        .operation()
        .submit(() => fail("exact non-ASCII DOI still skips"))
      assert_true(
        result.entries
        is [{ entry: { action: Existing, key: Some(key), .. }, .. }] &&
        key.0 == "AAAA2345",
      )
    },
    target_rows=[
      import_group_row("AAAA2345", { "itemType": "book", "DOI": "10.42/é" }),
    ],
  )
}

///|
async test "An unmappable import type uses a trustworthy runtime DOI alias before the creation gate" {
  with_import_library(
    (client, _) => {
      let source = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"futureType\",\"publisherDoi\":\"10.42/same\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/SAME\"}]",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        source,
      )
      assert_true(
        plan.entries()
        is [
          { action: Review, issue: Some(UnsupportedType), .. },
          { action: Duplicate(0), .. },
        ],
      )
    },
    extra_types=[
      {
        "itemType": "futureType",
        "fields": [{ "field": "publisherDoi", "baseField": "DOI" }],
        "creatorTypes": [],
      },
    ],
  )
}

///|
async test "A blank optional DOI is missing rather than an invalid nonempty DOI" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\" \\t\",\"date\":\"2020\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Lee\"}]}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
    )
    guard plan.entries()
      is [{ action: Create, write: Some(Object(fields)), .. }] else {
      fail("expected missing-DOI create")
    }
    assert_false(fields.contains("DOI"))
  })
}

///|
async test "ImportPlan snapshots appended tag names before awaiting schema and library reads" {
  let tags = ["Original"]
  with_import_library(
    (client, _) => {
      let source = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/snapshot\"}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        source,
        tags=tags[:],
      )
      assert_true(
        plan.entries()
        is [{ write: Some({ "tags": [{ "tag": "Original", .. }], .. }), .. }],
      )
    },
    on_schema=() => tags[0] = "Altered",
  )
}

///|
async test "ImportPlan snapshots a path selector and appends its selected collection without replacing the input collection" {
  let path = ["Reading"]
  with_import_library(
    (client, _) => {
      let source = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/snapshot\",\"collections\":[\"AAAA2345\"]}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        source,
        collection=Path(path),
      )
      assert_true(
        plan.entries()
        is [
          { write: Some({ "collections": ["AAAA2345", "BBBB2345"], .. }), .. },
        ],
      )
    },
    collections=[
      {
        "key": "AAAA2345",
        "version": 1,
        "library": { "id": 7, "type": "group" },
        "data": { "name": "Original", "parentCollection": false },
      },
      {
        "key": "BBBB2345",
        "version": 1,
        "library": { "id": 7, "type": "group" },
        "data": { "name": "Reading", "parentCollection": false },
      },
    ],
    on_schema=() => path[0] = "Altered",
  )
}

///|
async test "ImportOperation never falls back after a formerly resolved destination collection disappears" {
  let catalog : Array[Json] = [
    {
      "key": "AAAA2345",
      "version": 1,
      "library": { "id": 7, "type": "group" },
      "data": { "name": "Reading", "parentCollection": false },
    },
  ]
  with_import_library(
    (client, requests) => {
      let source = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/collection\"}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        source,
        collection=Name("Reading"),
      )
      let report = plan
        .operation()
        .submit(() => {
          let auth = client.authorize_import("Fixture import")
          catalog.clear()
          Some(auth)
        })
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(report.entries is [{ write_result: None, .. }])
      assert_false(requests.contains("/api/groups/7/items"))
    },
    collections=catalog,
    grant_key="SyntheticImport",
  )
}

///|
async test "Import rejects JS-trimmed literal tags before making a request" {
  with_import_library((client, requests) => {
    let source = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Example\"}",
    )
    let library = client.group_library(@sdk.GroupId::parse("7"))
    for tag in ["\u{00A0}Reading", "Reading\u{FEFF}"] {
      let result = Ok(@import.plan_import(library, source, tags=[tag])) catch {
        error => Err(error)
      }
      assert_true(result is Err(@import.InvalidImportTag))
    }
    assert_true(requests.is_empty())
  })
}

///|
async test "Zotero-whitespace-only titles remain reviewable after DOI matching" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"book\",\"title\":\"\\u3000\",\"DOI\":\"10.42/blank\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/blank\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
    )
    assert_true(
      plan.entries()
      is [
        { action: Review, issue: Some(IncompleteMetadata), .. },
        { action: Duplicate(0), .. },
      ],
    )
  })
}

///|
async test "Appended tag keeps an input automatic tag with the same Zotero-trimmed name" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/tag\",\"tags\":[{\"tag\":\"\\u00a0Reading\",\"type\":1}]}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
      tags=["Reading", "C++"],
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Create,
          write: Some({ "tags": [{ "type": 1, .. }, { "tag": "C++", .. }], .. }),
          ..
        },
      ],
    )
  })
}

///|
async test "A stable Chinese automatic tag permits distinct C++ and double-bar tags" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/tag\",\"tags\":[{\"tag\":\"\\u7ec4\\u4f1a\",\"type\":1}]}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
      tags=["C++", "||"],
    )
    assert_true(
      plan.entries()
      is [
        {
          action: Create,
          write: Some(
            {
              "tags": [
                { "tag": "组会", "type": 1, .. },
                { "tag": "C++", .. },
                { "tag": "||", .. },
              ],
              ..
            },
          ),
          ..
        },
      ],
    )
  })
}

///|
async test "An unproven Unicode tag overlap cannot dispatch a type-changing write" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/tag\",\"tags\":[{\"tag\":\"Cafe\\u0301\",\"type\":1}]}",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
      tags=["Café"],
    )
    assert_true(plan.entries() is [{ action: Review, write: None, .. }])
    ignore(
      plan.operation().submit(() => fail("unsafe tag merge must not authorize")),
    )
  })
}

///|
async test "Invalid access dates on unmapped rows do not reserve a DOI" {
  with_import_library((client, _) => {
    let source = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"futureType\",\"accessDate\":\"not-a-date\",\"DOI\":\"10.42/date\"},{\"itemType\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/date\"}]",
    )
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
    )
    assert_true(
      plan.entries() is [{ action: Failed, .. }, { action: Create, .. }],
    )
  })
}
