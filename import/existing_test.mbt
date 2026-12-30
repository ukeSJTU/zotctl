///|
async test "plan_import rejects Add without explicit memberships before I/O" {
  with_import_library((client, requests) => {
    let input = @import.ImportInput::parse(b"10.42/existing\n", format=DoiList)
    let result = Ok(
      @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
      ),
    ) catch {
      error => Err(error)
    }
    assert_true(result is Err(@import.MissingImportMembership))
    assert_true(requests.is_empty())
  })
}

///|
async test "plan_import previews a tag-only DOI append without resolving metadata" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse(b"10.42/.\n", format=DoiList)
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
        tags=["Reading"],
      )
      guard plan.entries()
        is [{ action: AddToExisting, write: Some(write), .. }] else {
        fail("expected an append to the existing DOI hit")
      }
      assert_eq(write, {
        "key": "AAAA2345",
        "version": 1,
        "tags": [{ "tag": "Reading" }],
      })
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "title": "Original",
        "DOI": "10.42/.",
        "tags": [],
        "collections": [],
      }),
    ],
  )
}

///|
async test "plan_import appends only the selected direct collection to a Zotero JSON hit" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse_zotero(
        b"{\"itemType\":\"book\",\"DOI\":\"10.42/group\",\"title\":\"Replacement\",\"collections\":[\"EEEE2345\"],\"tags\":[{\"tag\":\"ignored\"}]}",
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
        collection=Name("Reading"),
      )
      guard plan.entries()
        is [{ action: AddToExisting, write: Some(write), .. }] else {
        fail("expected an append to the existing DOI hit")
      }
      assert_eq(write, {
        "key": "AAAA2345",
        "version": 1,
        "collections": ["CCCC2345", "DDDD2345"],
      })
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "title": "Original",
        "DOI": "10.42/group",
        "tags": [{ "tag": "Old", "type": 1 }],
        "collections": ["CCCC2345"],
      }),
    ],
    collections=[
      import_existing_collection("CCCC2345", "Old", Json::string("DDDD2345")),
      import_existing_collection("DDDD2345", "Reading", Json::boolean(false)),
      import_existing_collection(
        "EEEE2345",
        "From the input",
        Json::boolean(false),
      ),
    ],
  )
}

///|
fn import_existing_collection(
  key : String,
  name : String,
  parent : Json,
) -> Json {
  {
    "key": key,
    "version": 1,
    "library": { "type": "group", "id": 7 },
    "data": { "name": name, "parentCollection": parent },
  }
}

///|
async test "ImportOperation sends both memberships in one strict conditional update" {
  with_import_append((client, writes) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let input = @import.ImportInput::parse(
      b"{\"type\":\"book\",\"DOI\":\"10.42/append\"}",
    )
    let report = @import.plan_import(
        library,
        input,
        on_existing=Add,
        collection=Name("Reading"),
        tags=["Old", "-组会 C++ || later", "-组会 C++ || later"],
      )
      .operation()
      .submit(() => Some(client.authorize("Synthetic import")))
    assert_eq(writes.length(), 1)
    assert_eq(writes[0], [
      {
        "key": "AAAA2345",
        "version": 1,
        "collections": ["CCCC2345", "DDDD2345"],
        "tags": [{ "tag": "Old", "type": 1 }, { "tag": "-组会 C++ || later" }],
      },
    ])
    assert_true(
      report.failure is None &&
      report.entries is [{ write_result: Some(Updated(_, _)), .. }],
    )
  })
}

///|
async test "ImportOperation continues from an updated original key to a create in input order" {
  with_import_append((client, writes) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"title\":\"New book\",\"DOI\":\"10.42/new\"}]",
    )
    let report = @import.plan_import(library, input, on_existing=Add, tags=[
        "Reading",
      ])
      .operation()
      .submit(() => Some(client.authorize("Synthetic import")))
    assert_eq(writes.length(), 2)
    assert_true(
      writes is [[{ "key": "AAAA2345", .. }], [{ "DOI": "10.42/new", .. }]],
    )
    assert_true(
      report.failure is None &&
      report.entries
      is [
        { write_result: Some(Updated(_, _)), .. },
        { write_result: Some(Created(_, _)), .. },
      ],
    )
  })
}

///|
async test "ImportOperation re-import skips an already appended tag without authorizing" {
  with_import_append((client, writes) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
    let prepared = @import.plan_import(library, input, on_existing=Add, tags=[
      "Reading", "Old",
    ])
    let first = prepared
      .operation()
      .submit(() => Some(client.authorize("Synthetic import")))
    assert_true(first.entries is [{ write_result: Some(Updated(_, _)), .. }])
    let second = @import.plan_import(library, input, on_existing=Add, tags=[
        "Reading", "Old",
      ])
      .operation()
      .submit(() => fail("no delta must not authorize"))
    assert_true(
      second.failure is None &&
      second.entries
      is [{ entry: { action: Existing, .. }, write_result: None, .. }],
    )
    assert_eq(writes.length(), 1)
  })
}

///|
async test "ImportOperation does not dispatch if an original skipped relationship drifts during authorization" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(
        b"10.42/skipped\n10.42/append\n",
        format=DoiList,
      )
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
        tags=["Reading"],
      )
      assert_true(
        plan.entries()
        is [{ action: Existing, .. }, { action: AddToExisting, .. }],
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes.is_empty())
      assert_true(
        report.failure
        is Some(
          { reason: VersionConflict, operation: "items.import.update", .. },
        ),
      )
    },
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Skipped",
      "DOI": "10.42/skipped",
      "tags": [{ "tag": "Reading" }],
      "collections": [],
    }),
    drift_after_authorize="EEEE2345",
  )
}

///|
async test "ImportPlan previews only newly appended relationships alongside the original object version" {
  with_import_append((client, writes) => {
    let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      input,
      on_existing=Add,
      tags=["Old", "New", "New"],
      collection=Name("Reading"),
    )
    guard plan.operation().report().entries
      is [{ entry: { addition: Some(delta), .. }, .. }] else {
      fail("expected append preview")
    }
    assert_eq(delta.version.0, 1L)
    assert_eq(delta.tags, ["New"])
    assert_true(delta.collections is [key] && key.0 == "DDDD2345")
    assert_true(writes.is_empty())
  })
}

///|
async test "ImportOperation retains Unknown after a lost response even when the original key now matches" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(
        report.entries
        is [
          {
            write_result: Some(Unknown({ checked_complete: true, .. })),
            check: Some(Current(_, true, true)),
            ..
          },
        ],
      )
    },
    lose_reply=true,
  )
}

///|
async test "ImportOperation stops after a confirmed create makes a pending exact DOI match ambiguous" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"New without DOI\",\"date\":\"2024\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Lee\"}]},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    created_doi="10.42/append",
  )
}

///|
async test "ImportOperation Add stops for an exact DOI conflict between two confirmed new keys" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"Explicit DOI\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"title\":\"No DOI\",\"date\":\"2024\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Lee\"}]},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(
        writes is [Array(first)] && first.length() == 2,
        msg="exact conflict must stop before the update batch",
      )
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: Some(Created(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    created_doi="10.42/NEW",
  )
}

///|
async test "ImportOperation Add checks new DOI collisions against unmentioned recycled records" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"New without DOI\",\"date\":\"2024\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Lee\"}]},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    created_doi="10.42/RECYCLED",
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Unmentioned",
      "DOI": "10.42/recycled",
      "deleted": true,
      "tags": [],
      "collections": [],
    }),
  )
}

///|
async test "ImportOperation Add stops for a new metadata candidate against a key without DOI" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"Shared title\",\"date\":\"2024\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    created_author="Lee",
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "shared title",
      "date": "2024",
      "creators": [{ "creatorType": "author", "lastName": "Lee" }],
      "tags": [],
      "collections": [],
    }),
  )
}

///|
async test "ImportOperation Add detects a metadata candidate between two confirmed creates" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"Shared title\",\"date\":\"2024\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Lee\"}]},{\"itemType\":\"book\",\"title\":\"Shared title\",\"date\":\"2024\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes is [Array(first)] && first.length() == 2)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: Some(Created(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    created_author="Lee",
  )
}

///|
async test "ImportOperation Add does not stop for duplicate pairs that predate the creation batch" {
  let prior = [
    import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Prior One",
      "DOI": "10.42/prior",
    }),
    import_group_row("FFFF2345", {
      "itemType": "book",
      "title": "Prior Two",
      "DOI": "10.42/PRIOR",
    }),
    import_group_row("GGGG2345", {
      "itemType": "book",
      "title": "Prior One",
      "date": "2024",
      "creators": [{ "creatorType": "author", "lastName": "Lee" }],
    }),
    import_group_row("HHHH2345", {
      "itemType": "book",
      "title": "prior one",
      "date": "2024",
      "creators": [{ "creatorType": "author", "lastName": "Lee" }],
    }),
  ]
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 2)
      assert_true(
        report.failure is None &&
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: Some(Updated(_, _)), .. },
        ],
      )
    },
    extra_rows=prior,
  )
}

///|
async test "ImportOperation Add permits shared metadata with two distinct valid DOIs" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"Shared title\",\"date\":\"2024\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 2)
      assert_true(
        report.failure is None &&
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: Some(Updated(_, _)), .. },
        ],
      )
    },
    created_author="Lee",
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "shared title",
      "date": "2024",
      "DOI": "10.42/distinct",
      "creators": [{ "creatorType": "author", "lastName": "Lee" }],
      "tags": [],
      "collections": [],
    }),
  )
}

///|
async test "ImportOperation updates 51 entries in strict batches of 50 and 1" {
  let extra = Array::makei(50, index => {
    import_group_row(import_fixture_key(index), {
      "itemType": "book",
      "title": "Existing \{index}",
      "DOI": "10.42/add\{index}",
      "tags": [],
      "collections": [],
    })
  })
  with_import_append(
    (client, writes) => {
      let text = "10.42/append\n" +
        Array::makei(50, index => "10.42/add\{index}\n").join("")
      let input = @import.ImportInput::parse(@utf8.encode(text), format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(
        writes is [Array(first), [{ "key": String(last), .. }]] &&
        first.length() == 50 &&
        last == import_fixture_key(49),
      )
      assert_true(
        report.failure is None &&
        report.entries
        .iter()
        .all(row => row.write_result is Some(Updated(_, _))),
      )
      assert_eq(
        report.entries[50].before_version.map(version => version.0),
        Some(55L),
      )
    },
    extra_rows=extra,
  )
}

///|
async test "ImportOperation stops after one 412 in the first 50 updates and preserves independent confirmations" {
  let extra = Array::makei(50, index => {
    import_group_row(import_fixture_key(index), {
      "itemType": "book",
      "title": "Existing \{index}",
      "DOI": "10.42/add\{index}",
      "tags": [],
      "collections": [],
    })
  })
  with_import_append(
    (client, writes) => {
      let text = "10.42/append\n" +
        Array::makei(50, index => "10.42/add\{index}\n").join("")
      let input = @import.ImportInput::parse(@utf8.encode(text), format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes is [Array(first)] && first.length() == 50)
      assert_true(
        report.entries[0].write_result
        is Some(
          Rejected(
            {
              reason: VersionConflict,
              http_status: Some(412),
              operation: "items.import.update",
              ..
            },
          ),
        ),
      )
      assert_true(report.entries[0].check is Some(Current(_, false, true)))
      assert_true(
        report.entries[1:50]
        .iter()
        .all(row => row.write_result is Some(Updated(_, _))),
      )
      assert_true(report.entries[50].write_result is None)
    },
    extra_rows=extra,
    reject_key="AAAA2345",
  )
}

///|
async test "ImportOperation keeps create-update-create as three physical batches" {
  with_import_append((client, writes) => {
    let input = @import.ImportInput::parse_zotero(
      b"[{\"itemType\":\"book\",\"title\":\"First\",\"DOI\":\"10.42/first\"},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"title\":\"Last\",\"DOI\":\"10.42/last\"}]",
    )
    let report = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
        tags=["Reading"],
      )
      .operation()
      .submit(() => Some(client.authorize("Synthetic import")))
    assert_true(
      writes
      is [
        [{ "DOI": "10.42/first", .. }],
        [{ "key": "AAAA2345", .. }],
        [{ "DOI": "10.42/last", .. }],
      ],
    )
    assert_true(
      report.failure is None &&
      report.entries
      is [
        { write_result: Some(Created(_, _)), .. },
        { write_result: Some(Updated(_, _)), .. },
        { write_result: Some(Created(_, _)), .. },
      ],
    )
  })
}

///|
async test "ImportOperation keeps update-create-update as three physical batches" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"DOI\":\"10.42/another\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(
        writes
        is [
          [{ "key": "AAAA2345", .. }],
          [{ "DOI": "10.42/new", .. }],
          [{ "key": "EEEE2345", .. }],
        ],
      )
      assert_true(
        report.failure is None &&
        report.entries
        is [
          { write_result: Some(Updated(_, _)), .. },
          { write_result: Some(Created(_, _)), .. },
          { write_result: Some(Updated(_, _)), .. },
        ],
      )
    },
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Second original",
      "DOI": "10.42/another",
      "tags": [],
      "collections": [],
    }),
  )
}

///|
async test "ImportOperation detects original-key detail drift before reaching authorization" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => fail("detail drift must not reach authorization"))
      assert_true(writes.is_empty())
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
    },
    detail_drift=true,
  )
}

///|
async test "ImportOperation uses only the numeric personal route after witnessing a positive account" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.personal_library(),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(
        report.entries
        is [
          { personal_user_id: Some(17L), write_result: Some(Updated(_, _)), .. },
        ],
      )
    },
    personal_user=17,
  )
}

///|
async test "ImportOperation keeps observed anonymous personal Some(0) on users/0" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let plan = @import.plan_import(
        client.personal_library(),
        input,
        on_existing=Add,
        tags=["Reading"],
      )
      assert_true(plan.target().2 == Some(0L))
      let report = plan
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(
        report.entries
        is [
          { personal_user_id: Some(0L), write_result: Some(Updated(_, _)), .. },
        ],
      )
    },
    personal_user=0,
  )
}

///|
async test "ImportOperation rejects observable personal account switches during authorization" {
  for user in [0, 17] {
    with_import_append(
      (client, writes) => {
        let input = @import.ImportInput::parse(
          b"10.42/append\n",
          format=DoiList,
        )
        let report = @import.plan_import(
            client.personal_library(),
            input,
            on_existing=Add,
            tags=["Reading"],
          )
          .operation()
          .submit(() => Some(client.authorize("Synthetic import")))
        assert_true(writes.is_empty())
        assert_true(report.failure is Some({ reason: LibraryMismatch, .. }))
      },
      personal_user=user,
      switch_user=true,
    )
  }
}

///|
async test "ImportOperation never confirms an update at the pre-dispatch library version" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(
        report.entries
        is [
          {
            write_result: Some(Unknown(_)),
            check: Some(Current(_, true, true)),
            ..
          },
        ],
      )
    },
    old_receipt=true,
  )
}

///|
async test "ImportOperation retains an independent update confirmation but stops continuation across a library version gap" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Updated(_, version)), .. },
          { write_result: None, .. },
        ] &&
        version.0 == 7L,
      )
    },
    version_gap=true,
  )
}

///|
async test "plan_import adds only the first structurally valid row with a unique active exact DOI" {
  let originals = [
    ("AAAA2345", "10.42/unique", false),
    ("BBBB2345", "10.42/recycled", true),
    ("CCCC2345", "10.42/conflict", false),
    ("DDDD2345", "10.42/conflict", true),
  ].map(row => {
    import_group_row(row.0, {
      "itemType": "book",
      "title": "Original",
      "DOI": row.1,
      "deleted": row.2,
      "tags": [],
      "collections": [],
    })
  })
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"DOI\":\"10.42/unique\",\"tags\":{}},{\"itemType\":\"book\",\"DOI\":\"10.42/unique\"},{\"itemType\":\"book\",\"DOI\":\"https://doi.org/10.42/UNIQUE\"},{\"itemType\":\"book\",\"DOI\":\"10.42/recycled\"},{\"itemType\":\"book\",\"DOI\":\"10.42/conflict\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .report()
      assert_true(
        report.entries
        is [
          { entry: { action: Failed, issue: Some(InvalidRow), .. }, .. },
          { entry: { action: AddToExisting, .. }, .. },
          { entry: { action: Duplicate(1), key: Some(key), .. }, .. },
          {
            entry: {
              action: Review,
              candidates: [ExactLibraryCandidate(_, true)],
              ..
            },
            ..
          },
          { entry: { action: Review, candidates: [_, _], .. }, .. },
        ] &&
        key.0 == "AAAA2345",
      )
    },
    target_rows=originals,
  )
}

///|
async test "plan_import leaves protected or ambiguous original relationships in Review without authorization" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse(
        b"10.42/protected\n10.42/duplicates\n10.42/missing\n",
        format=DoiList,
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => fail("unsafe originals must not authorize"))
      assert_true(
        report.entries.length() == 3 &&
        report.entries
        .iter()
        .all(row => {
          row.entry.action is Review &&
          row.entry.issue is Some(UnsafeExistingItem) &&
          row.write_result is None
        }),
      )
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "title": "Original",
        "DOI": "10.42/protected",
        "extra": "ISBN: keep exactly",
        "tags": [],
        "collections": [],
      }),
      import_group_row("BBBB2345", {
        "itemType": "book",
        "title": "Original",
        "DOI": "10.42/duplicates",
        "tags": [{ "tag": "Old" }, { "tag": "Old", "type": 1 }],
        "collections": [],
      }),
      import_group_row("CCCC2345", {
        "itemType": "book",
        "title": "Original",
        "DOI": "10.42/missing",
        "collections": [],
      }),
    ],
  )
}

///|
async test "plan_import keeps a verified no-op Existing even when an unrelated relationship is unavailable" {
  with_import_library(
    (client, _) => {
      let input = @import.ImportInput::parse(b"10.42/noop\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Old"],
        )
        .operation()
        .submit(() => fail("no change must not authorize"))
      assert_true(
        report.entries
        is [
          {
            entry: { action: Existing, addition: None, .. },
            write_result: None,
            ..
          },
        ],
      )
    },
    target_rows=[
      import_group_row("AAAA2345", {
        "itemType": "book",
        "title": "Original",
        "DOI": "10.42/noop",
        "tags": [{ "tag": "Old", "type": 1 }],
      }),
    ],
  )
}

///|
async test "ImportOperation checks same-version update details again after authorization" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let mut approvals = 0
      let operation = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
        tags=["Reading"],
      ).operation()
      let report = operation.submit(() => {
        approvals += 1
        Some(client.authorize("Synthetic import"))
      })
      assert_eq(approvals, 1)
      assert_true(writes.is_empty())
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(report.entries is [{ write_result: None, .. }])
    },
    detail_drift_after_authorize=true,
  )
}

///|
async test "ImportOperation preserves a confirmed partial receipt without attributing the omitted save" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"DOI\":\"10.42/another\"},{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes is [Array(first)] && first.length() == 2)
      assert_true(
        report.entries
        is [
          { write_result: Some(Updated(_, _)), .. },
          {
            write_result: Some(Unknown({ index: 1, .. })),
            check: Some(Current(_, true, true)),
            ..
          },
          { write_result: None, .. },
        ],
      )
    },
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Second original",
      "DOI": "10.42/another",
      "tags": [],
      "collections": [],
    }),
    omit_receipt_key="EEEE2345",
  )
}

///|
async test "ImportOperation never recreates an original key deleted during authorization" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes.is_empty())
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [{ entry: { action: AddToExisting, .. }, write_result: None, .. }],
      )
    },
    delete_after_authorize=true,
  )
}

///|
async test "ImportOperation cancellation after update dispatch leaves Unknown and never replays" {
  let sent = @async.Semaphore(1, initial_value=0)
  let blocked = @async.Semaphore(1, initial_value=0)
  @async.with_timeout(6000, () => {
    with_import_append(
      (client, writes) => {
        let input = @import.ImportInput::parse_zotero(
          b"[{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"}]",
        )
        let operation = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        ).operation()
        @async.with_task_group(tasks => {
          let active = tasks.spawn(
            () => {
              operation.submit(() => Some(client.authorize("Synthetic import")))
            },
            allow_failure=true,
          )
          sent.acquire()
          active.cancel()
          let canceled = Ok(active.wait()) catch { error => Err(error) }
          assert_true(canceled is Err(_))
        })
        assert_true(
          operation.report().entries
          is [
            { write_result: Some(Unknown({ index: 0, .. })), check: None, .. },
            { write_result: None, .. },
          ],
        )
        let replay = Ok(
          operation.submit(() => fail("replay must not request authorization")),
        ) catch {
          error => Err(error)
        }
        assert_true(replay is Err(@import.AlreadySubmitted))
        assert_eq(writes.length(), 1)
      },
      after_write=() => {
        sent.release()
        blocked.acquire()
      },
    )
  })
}

///|
async test "ImportOperation redacts earlier update keys and append names after a later grant collision" {
  let extra = Array::makei(50, index => {
    import_group_row(import_fixture_key(index), {
      "itemType": "book",
      "title": "Existing \{index}",
      "DOI": "10.42/add\{index}",
      "tags": [],
      "collections": [],
    })
  })
  with_import_append(
    (client, writes) => {
      let text = "10.42/append\n" +
        Array::makei(50, index => "10.42/add\{index}\n").join("")
      let input = @import.ImportInput::parse(@utf8.encode(text), format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["AAAA2345"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes is [Array(first)] && first.length() == 50)
      assert_true(report.failure is Some({ reason: InputError, .. }))
      assert_true(
        report.entries[0]
        is {
          entry: {
            key: None,
            candidates: [],
            addition: Some({ tags: [], .. }),
            ..
          },
          write_result: Some(Updated(None, _)),
          ..
        },
      )
      assert_true(
        report.entries[50]
        is {
          entry: { addition: Some({ tags: [], .. }), .. },
          write_result: None,
          ..
        },
      )
    },
    extra_rows=extra,
    second_grant="AAAA2345",
  )
}

///|
async test "ImportOperation refuses a second cooldown restart during update preflight" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes.is_empty())
      assert_true(report.failure is Some({ reason: InputError, .. }))
      assert_true(report.entries is [{ write_result: None, .. }])
    },
    throttled_rounds=2,
  )
}

///|
async test "ImportOperation cancellation while awaiting authorization leaves the append undispatched" {
  let reached = @async.Semaphore(1, initial_value=0)
  let blocked = @async.Semaphore(1, initial_value=0)
  @async.with_timeout(6000, () => {
    with_import_append((client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let operation = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        input,
        on_existing=Add,
        tags=["Reading"],
      ).operation()
      @async.with_task_group(tasks => {
        let active = tasks.spawn(
          () => {
            operation.submit(() => {
              reached.release()
              blocked.acquire()
              fail("canceled authorization returned")
            })
          },
          allow_failure=true,
        )
        reached.acquire()
        active.cancel()
        let canceled = Ok(active.wait()) catch { error => Err(error) }
        assert_true(canceled is Err(_))
      })
      assert_true(
        operation.report().entries is [{ write_result: None, check: None, .. }],
      )
      assert_true(writes.is_empty())
    })
  })
}

///|
async test "ImportOperation stops on an unexplained checkpoint key even at the expected library version" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"DOI\":\"10.42/append\"},{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Updated(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    unexplained_key=true,
  )
}

///|
async test "ImportOperation binds the final original-key detail read to the witnessed schema" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/append\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_true(writes.is_empty())
      assert_true(
        report.failure
        is Some(
          { reason: VersionConflict, operation: "items.import.update", .. },
        ),
      )
    },
    detail_schema_after_authorize="45",
  )
}

///|
async test "ImportOperation update checkpoint keeps a historical create grant cooldown private" {
  assert_import_checkpoint_cooldown(false)
}

///|
async test "ImportOperation update checkpoint keeps the current update grant cooldown private" {
  assert_import_checkpoint_cooldown(false, current=true)
}

///|
async test "ImportOperation create checkpoint keeps a historical update grant cooldown private" {
  assert_import_checkpoint_cooldown(true)
}

///|
async test "ImportOperation create checkpoint keeps the current create grant cooldown private" {
  assert_import_checkpoint_cooldown(true, current=true)
}

///|
async fn assert_import_checkpoint_cooldown(
  first_update : Bool,
  current~ : Bool = false,
) -> Unit {
  let append = "{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}"
  let create = "{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"}"
  let last = if first_update {
    "{\"itemType\":\"book\",\"DOI\":\"10.42/another\"}"
  } else {
    "{\"itemType\":\"book\",\"title\":\"Last\",\"DOI\":\"10.42/last\"}"
  }
  let rows = if first_update {
    [append, create, last]
  } else {
    [create, append, last]
  }
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        @utf8.encode("[" + rows.join(",") + "]"),
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 2)
      assert_true(
        report.failure
        is Some({ reason: HttpError, retry_after_seconds: None, .. }),
      )
      assert_true(
        report.entries[:2]
        .iter()
        .all(row => row.write_result is Some(Created(_, _) | Updated(_, _))),
      )
      assert_true(report.entries[2].write_result is None)
      let later = Ok(client.server_info()) catch { error => Err(error) }
      assert_true(
        later
        is Err(
          @sdk.ClientError({ reason: HttpError, retry_after_seconds: None, .. }),
        ),
      )
    },
    first_grant?=if current { None } else { Some("9876543") },
    second_grant?=if current { Some("9876543") } else { None },
    checkpoint_delay="9876543",
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Second original",
      "DOI": "10.42/another",
      "tags": [],
      "collections": [],
    }),
  )
}

///|
async test "ImportOperation stops if a confirmed new key loses a relationship at the same version" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse_zotero(
        b"[{\"itemType\":\"book\",\"title\":\"New\",\"DOI\":\"10.42/new\"},{\"itemType\":\"book\",\"DOI\":\"10.42/append\"}]",
      )
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["Reading"],
        )
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.length(), 1)
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries
        is [
          { write_result: Some(Created(_, _)), .. },
          { write_result: None, .. },
        ],
      )
    },
    created_relationship_drift=true,
  )
}

///|
async test "plan_import treats an exact existing automatic tag outside the replay subset as a no-op" {
  with_import_append(
    (client, writes) => {
      let input = @import.ImportInput::parse(b"10.42/another\n", format=DoiList)
      let report = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          input,
          on_existing=Add,
          tags=["é"],
        )
        .operation()
        .submit(() => fail("no relationship change must not authorize"))
      assert_true(
        report.entries
        is [
          {
            entry: { action: Existing, addition: None, .. },
            write_result: None,
            ..
          },
        ],
      )
      assert_true(writes.is_empty())
    },
    second=import_group_row("EEEE2345", {
      "itemType": "book",
      "title": "Another",
      "DOI": "10.42/another",
      "tags": [{ "tag": "é", "type": 1 }],
      "collections": [],
    }),
  )
}

///|
async fn with_import_append(
  run : async (@sdk.Client, Array[Json]) -> Unit,
  second? : Json,
  drift_after_authorize? : String,
  delete_after_authorize~ : Bool = false,
  lose_reply~ : Bool = false,
  after_write? : async () -> Unit,
  created_doi? : String,
  created_author? : String,
  created_relationship_drift~ : Bool = false,
  extra_rows~ : Array[Json] = [],
  reject_key? : String,
  detail_drift~ : Bool = false,
  detail_drift_after_authorize~ : Bool = false,
  detail_schema_after_authorize? : String,
  personal_user? : Int32,
  first_grant? : String,
  second_grant? : String,
  checkpoint_delay? : String,
  switch_user~ : Bool = false,
  old_receipt~ : Bool = false,
  omit_receipt_key? : String,
  version_gap~ : Bool = false,
  throttled_rounds~ : Int32 = 0,
  unexplained_key~ : Bool = false,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let writes = []
  let mut version = 5
  let mut created = 0
  let mut authorizations = 0
  let mut authorized_detail_requests = 0
  let mut observed_user = false
  fn issued_key(number : Int32) -> String {
    match (number, first_grant, second_grant) {
      (1, Some(key), _) | (2, _, Some(key)) => key
      _ => "SyntheticAppendAuthorization\{number}"
    }
  }
  let route = match personal_user {
    Some(user) => "/api/users/\{user}/items"
    None => "/api/groups/7/items"
  }
  let rows = [
    import_group_row("AAAA2345", {
      "itemType": "book",
      "title": "Original",
      "DOI": "10.42/append",
      "tags": [{ "tag": "Old", "type": 1 }],
      "collections": ["CCCC2345"],
    }),
    ..extra_rows,
  ]
  if second is Some(row) {
    rows.push(row)
  }
  if personal_user is Some(user) {
    for row in rows {
      guard row is Object(fields) else { fail("invalid fixture") }
      fields["library"] = {
        "type": "user",
        "id": Json::number(user.to_double()),
      }
    }
  }
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((request, conn) => {
        let path = request.path
        let mut count = 1
        let mut response_version = None
        let mut doc = Json::empty_object()
        if request.meth is Get {
          assert_true(request.headers.get("Zotero-API-Key") is None)
          if path == "/api/schema" {
            doc = {
              "version": 44,
              "itemTypes": [
                {
                  "itemType": "book",
                  "fields": [
                    { "field": "title" },
                    { "field": "DOI" },
                    { "field": "date" },
                  ],
                  "creatorTypes": [{ "creatorType": "author" }],
                },
              ],
            }
          } else if path.has_prefix("/api/groups/7/collections?") {
            count = 2
            doc = [
              import_existing_collection(
                "CCCC2345",
                "Old",
                Json::boolean(false),
              ),
              import_existing_collection(
                "DDDD2345",
                "Reading",
                Json::boolean(false),
              ),
            ]
          } else if path.has_prefix(route + "?") ||
            (
              personal_user is Some(_) &&
              !observed_user &&
              path.has_prefix("/api/users/0/items?")
            ) {
            if !path.has_suffix("&format=versions") {
              observed_user = true
            }
            let table = Map([])
            for row in rows {
              guard row is { "key": String(key), "version": v, .. } else {
                fail("fixture version")
              }
              table[key] = v
            }
            count = rows.length()
            doc = if path.has_suffix("&format=versions") {
              Json::object(table)
            } else {
              Json::array(rows)
            }
          } else if path.has_prefix(route + "/") {
            if authorizations > 0 {
              let index = authorized_detail_requests
              authorized_detail_requests += 1
              if index / 2 < throttled_rounds && index % 2 == 0 {
                conn.send_response(429, "Synthetic cooldown", extra_headers={
                  "Zotero-Server-ID": "append-fixture",
                  "Retry-After": "0",
                })
                conn.end_response()
                return
              }
            }
            guard rows
              .iter()
              .find_first(row => {
                row is { "key": String(key), .. } && path == route + "/" + key
              })
              is Some(row) &&
              row is { "version": object_version, .. } else {
              fail("fixture row not found")
            }
            response_version = Some(object_version.stringify())
            if (
                detail_drift ||
                (detail_drift_after_authorize && authorizations > 0)
              ) &&
              row is Object(fields) &&
              fields.get("data") is Some(Object(data)) {
              let changed = data.copy()
              changed["collections"] = ["EEEE2345"]
              let envelope = fields.copy()
              envelope["data"] = Json::object(changed)
              doc = Json::object(envelope)
            } else {
              doc = row
            }
          } else {
            assert_eq(path, "/api/")
            if writes.length() == 2 && checkpoint_delay is Some(delay) {
              conn.send_response(429, "Synthetic cooldown", extra_headers={
                "Zotero-Server-ID": "append-fixture",
                "Retry-After": delay,
              })
              conn.end_response()
              return
            }
          }
        } else if path == "/api/local/authorize" {
          assert_true(request.meth is Post)
          ignore(conn.read_all())
          authorizations += 1
          fn drift(candidate : Json) -> Unit {
            if candidate is { "key": String(key), "data": Object(fields), .. } &&
              drift_after_authorize == Some(key) {
              fields["tags"] = [{ "tag": "Changed during authorization" }]
            }
          }
          for row in rows {
            drift(row)
            if switch_user && row is Object(fields) {
              fields["library"] = { "type": "user", "id": 42 }
            }
          }
          if delete_after_authorize {
            rows.clear()
            version += 1
          }
          doc = { "key": issued_key(authorizations), "remember": false }
        } else {
          assert_true(request.meth is Post)
          assert_eq(path, route)
          assert_eq(
            request.headers.get("Zotero-API-Key"),
            Some(issued_key(authorizations)),
          )
          assert_eq(
            request.headers.get("If-Unmodified-Since-Version"),
            Some(version.to_string()),
          )
          let wire = @json.parse(conn.text.read_all())
          writes.push(wire)
          if version_gap && writes.length() == 1 {
            version += 1
          }
          guard wire is Array(items) && items.length() is (1..<=50) else {
            fail("invalid payload")
          }
          let keys : Map[String, Json] = Map([])
          let successful : Map[String, Json] = Map([])
          let failed : Map[String, Json] = Map([])
          for ordinal, item in items {
            guard item is Object(patch) else { fail("invalid row") }
            if reject_key is Some(key) &&
              patch.get("key") == Some(Json::string(key)) {
              failed[ordinal.to_string()] = {
                "key": key,
                "code": 412,
                "message": "Synthetic conflict",
              }
              continue
            }
            version += 1
            let (key, saved) = if patch.get("key") is Some(String(key)) {
              assert_true(request.headers.get("Zotero-Write-Token") is None)
              let position = for index, row in rows {
                if row is { "key": String(name), .. } && name == key {
                  break Some(index)
                }
              } nobreak {
                None
              }
              guard position is Some(index) &&
                rows[index] is Object(envelope) &&
                envelope.get("data") is Some(Object(original)) else {
                fail("invalid fixture")
              }
              assert_eq(patch.get("version"), envelope.get("version"))
              let data = original.copy()
              for name, value in patch {
                assert_true(
                  name is ("tags" | "collections" | "key" | "version"),
                )
                if name is ("tags" | "collections") {
                  data[name] = value
                }
              }
              let saved = envelope.copy()
              saved["version"] = Json::number(version.to_double())
              saved["data"] = Json::object(data)
              rows[index] = Json::object(saved)
              (key, rows[index])
            } else {
              assert_true(request.headers.get("Zotero-Write-Token") is Some(_))
              let saved_fields = patch.copy()
              if created_doi is Some(doi) && !saved_fields.contains("DOI") {
                saved_fields["DOI"] = Json::string(doi)
              }
              if created_author is Some(name) &&
                !saved_fields.contains("creators") {
                saved_fields["creators"] = [
                  { "creatorType": "author", "lastName": name },
                ]
              }
              let item = Json::object(saved_fields)
              let key = import_fixture_key(150 + created)
              created += 1
              let saved : Json = {
                "key": key,
                "version": Json::number(version.to_double()),
                "library": { "type": "group", "id": 7 },
                "data": item,
              }
              if created_relationship_drift &&
                saved is Object(envelope) &&
                item is Object(fields) {
                let changed = fields.copy()
                changed["tags"] = Json::array([])
                let readback = envelope.copy()
                readback["data"] = Json::object(changed)
                rows.push(Json::object(readback))
              } else {
                rows.push(saved)
              }
              (key, saved)
            }
            guard omit_receipt_key != Some(key) else { continue }
            keys[ordinal.to_string()] = Json::string(key)
            successful[ordinal.to_string()] = if old_receipt &&
              saved is Object(fields) {
              let stale = fields.copy()
              stale["version"] = Json::number((version - 1).to_double())
              Json::object(stale)
            } else {
              saved
            }
          }
          if unexplained_key && writes.length() == 1 {
            rows.push(
              import_group_row("FFFF2345", {
                "itemType": "book",
                "title": "Unrelated",
                "DOI": "10.42/unrelated",
                "tags": [],
                "collections": [],
              }),
            )
          }
          if after_write is Some(pause) {
            pause()
          }
          if lose_reply {
            conn.close()
            return
          }
          doc = {
            "success": Json::object(keys),
            "successful": Json::object(successful),
            "unchanged": {},
            "failed": Json::object(failed),
          }
        }
        conn.send_response(200, "Synthetic", extra_headers={
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": if authorizations > 0 &&
            path.has_prefix(route + "/") {
            detail_schema_after_authorize.unwrap_or("44")
          } else {
            "44"
          },
          "Zotero-Server-ID": "append-fixture",
          "Last-Modified-Version": response_version.unwrap_or(
            version.to_string(),
          ),
          "Total-Results": count.to_string(),
        })
        conn.text.write(doc.stringify())
        conn.end_response()
      })
    })
    run(@sdk.Client::new(base_url="http://\{server.local_addr()}/api/"), writes)
  })
}
