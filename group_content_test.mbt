///|
async fn with_group_content(
  check : async (@zotctl.Client, @zotctl.Library, Array[@http.RequestHeader]) -> Unit,
) -> Unit {
  with_groups(
    (_, conn) => conn.send_response(404, "unexpected personal route"),
    (client, requests) => {
      let library = client.group_library(@zotctl.GroupId::parse("7"))
      check(client, library, requests)
    },
  )
}

///|
async test "group Items::get is rejected before discovery" {
  with_group_content((_, group, requests) => {
    let key = @zotctl.ItemKey::parse("ABCD2345")
    expect_library_input("items.get", () => ignore(group.items().get(key)))
    assert_true(requests.is_empty())
  })
}

///|
async test "group Items::get_many is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    let key = @zotctl.ItemKey::parse("ABCD2345")
    expect_library_input("items.get_many", () => {
      ignore(group.items().get_many([key.0]))
    })
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Items::list is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    expect_library_input("items.list", () => ignore(group.items().list(limit=1)))
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Items::search is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    expect_library_input("items.search", () => {
      ignore(group.items().search(@zotctl.ItemQuery::new(keyword="example")))
    })
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Items::export_items is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    let key = @zotctl.ItemKey::parse("ABCD2345")
    expect_library_input("items.export_items", () => {
      ignore(group.items().export_items([key], BibTeX))
    })
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Items::export_keys is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    expect_library_input("items.export_items", () => {
      ignore(group.items().export_keys(["ABCD2345"], BibTeX))
    })
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Items::export_keys rejects the library before an empty selection" {
  with_group_content((_, group, requests) => {
    expect_library_input("items.export_items", () => {
      ignore(group.items().export_keys([], BibTeX))
    })
    assert_true(requests.is_empty())
  })
}

///|
async test "group Items::preview_create is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    expect_library_input("items.preview_create", () => {
      ignore(
        group.items().preview_create(@zotctl.NewItem::note(Text("example"))),
      )
    })
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Notes::preview_update is rejected without requests" {
  with_group_content((client, group, requests) => {
    ignore(client.server_info())
    expect_library_input("notes.preview_update", () => {
      ignore(
        group
        .notes()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), Text("replacement")),
      )
    })
    assert_eq(requests.map(req => req.path), ["/api/"])
  })
}

///|
async test "group Items::get_many rejects the library before invalid key results" {
  with_group_content((_, group, requests) => {
    expect_library_input("items.get_many", () => {
      ignore(group.items().get_many(["bad"]))
    })
    assert_true(requests.is_empty())
  })
}

///|
async fn with_cached_personal_items(
  check : async (
    @zotctl.Items,
    @zotctl.Item,
    @zotctl.Page[@zotctl.Item],
    Array[@http.RequestHeader],
  ) -> Unit,
) -> Unit {
  with_groups(
    (req, conn) => {
      let body =
        #|{"key":"ABCD2345","version":2,"library":{"type":"user","id":0},"data":{"key":"ABCD2345","version":2,"itemType":"note","note":"example"}}
      let headers : Map[@http.CaseInsensitiveString, String] = {
        "Last-Modified-Version": "2",
        "Zotero-Server-ID": "groups-fixture",
        "Total-Results": "1",
      }
      conn.send_response(200, "OK", extra_headers=headers)
      if req.path.has_prefix("/api/users/0/items?") {
        conn.text.write("[\{body}]")
      } else {
        assert_eq(req.path, "/api/users/0/items/ABCD2345")
        conn.text.write(body)
      }
    },
    (client, requests) => {
      let personal = client.personal_library().items()
      let group = client.group_library(@zotctl.GroupId::parse("7")).items()
      let cached = personal.get(@zotctl.ItemKey::parse("ABCD2345"))
      let page = personal.list()
      assert_true(cached.library is Personal)
      assert_eq(cached.server_id.0, page.server_id.0)
      guard page.entries is [entry] else { fail("expected one cached item") }
      assert_eq(entry.key.0, cached.key.0)
      requests.clear()
      check(group, cached, page, requests)
    },
  )
}

///|
async test "group Items::get_if_modified rejects a valid same-instance personal cache" {
  with_cached_personal_items((items, cached, _, requests) => {
    expect_library_input("items.get_if_modified", () => {
      ignore(items.get_if_modified(cached.key, cached))
    })
    assert_true(requests.is_empty())
  })
}

///|
async test "group Items::list_if_modified rejects a valid same-instance personal cache" {
  with_cached_personal_items((items, _, page, requests) => {
    expect_library_input("items.list_if_modified", () => {
      ignore(items.list_if_modified(page))
    })
    assert_true(requests.is_empty())
  })
}

///|
async fn with_group_write(
  check : async (
    @zotctl.Library,
    @zotctl.NoteUpdatePreview,
    @zotctl.Authorization,
    Array[String],
  ) -> Unit,
) -> Unit {
  create_service(
    conn => send_created(conn, created_document()),
    (client, paths, tokens, payloads) => {
      let personal = client.personal_library()
      let group = client.group_library(@zotctl.GroupId::parse("7"))
      let preview = personal
        .notes()
        .preview_update(@zotctl.ItemKey::parse("ABCD2345"), Text("replacement"))
      let grant = client.authorize("Fixture")
      assert_false(grant.remember)
      paths.clear()
      check(group, preview, grant, paths)
      assert_true(paths.is_empty() && tokens.is_empty() && payloads.is_empty())
      let created = personal
        .items()
        .create(@zotctl.NewItem::note(Text("personal")))
        .submit(grant)
      assert_true(created is Created(key, _) && key.0 == "EFGH2345")
      assert_eq(paths, ["/api/", "/api/users/0/items"])
      assert_eq(tokens.length(), 1)
      assert_eq(payloads.length(), 1)
    },
    remember=false,
    get=(req, conn) => {
      assert_eq(req.path, "/api/users/0/items/ABCD2345")
      note_detail(
        conn,
        { "itemType": "note", "note": "original" },
        instance=Some("writer"),
      )
    },
  )
}

///|
async test "group Items::create cannot dispatch or spend a personal grant" {
  with_group_write((group, _, grant, paths) => {
    let operation = group.items().create(@zotctl.NewItem::note(Text("group")))
    assert_true(operation.outcome() is None)
    assert_true(paths.is_empty())
    expect_library_input("items.create", () => ignore(operation.submit(grant)))
    assert_true(operation.outcome() is None)
  })
}

///|
async test "group Items::create_many cannot dispatch or spend a personal grant" {
  with_group_write((group, _, grant, paths) => {
    let operation = group
      .items()
      .create_many([@zotctl.NewItem::note(Text("group"))])
    assert_true(
      operation.outcomes() is [None] && operation.next_index() is Some(0),
    )
    assert_true(paths.is_empty())
    expect_library_input("items.create_many", () => operation.submit_next(grant))
    assert_true(
      operation.outcomes() is [None] && operation.next_index() is Some(0),
    )
  })
}

///|
async test "group Items::create_batch cannot dispatch or spend a personal grant" {
  with_group_write((group, _, grant, paths) => {
    let operation = group
      .items()
      .create_batch([@zotctl.NewItem::note(Text("group"))])
    assert_true(operation.outcomes() is None)
    assert_true(paths.is_empty())
    expect_library_input("items.create_batch", () => {
      ignore(operation.submit(grant))
    })
    assert_true(operation.outcomes() is None)
  })
}

///|
async test "group Notes::update cannot dispatch or spend a personal grant" {
  with_group_write((group, preview, grant, paths) => {
    let operation = group.notes().update(preview)
    assert_true(operation.outcome() is None)
    assert_true(paths.is_empty())
    expect_library_input("notes.update", () => ignore(operation.submit(grant)))
    assert_true(operation.outcome() is None)
  })
}
