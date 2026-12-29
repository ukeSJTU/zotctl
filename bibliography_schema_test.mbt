///|
async test "dynamic bibliography uses the runtime snapshot not caller-mutated schema JSON" {
  with_schema((client, fixture) => {
    let runtime =
      #|{"version":44,"itemTypes":[{"itemType":"book","fields":[{"field":"title"},{"field":"runtimeField"}],"creatorTypes":[{"creatorType":"runtimeRole"}]}]}
    fixture.body = @utf8.encode(runtime)
    let schema = client.schema()
    guard schema.raw is { "itemTypes": Array(rows), .. } else {
      fail("schema shape")
    }
    rows.clear()
    let input =
      #|{"itemType":"book","runtimeField":"Example","creators":[{"creatorType":"runtimeRole","name":"Example Lab"}]}
    let draft = schema.new_item(input)
    assert_eq(draft.to_json(), @json.parse(input))
    assert_eq(fixture.requests, ["/api/", "/api/schema"])
  })
}

///|
async test "dynamic bibliography rejects reserved data even when advertised by schema" {
  with_schema((client, fixture) => {
    let runtime =
      #|{"version":44,"itemTypes":[{"itemType":"book","fields":[{"field":"title"},{"field":"extra"},{"field":"key"},{"field":"publisher","baseField":"parentItem"}],"creatorTypes":[]}]}
    fixture.body = @utf8.encode(runtime)
    let schema = client.schema()
    for key in ["extra", "key", "parentItem"] {
      let fields : Map[String, Json] = {
        "itemType": "book",
        "title": "Example",
      }
      fields[key] = "private-sentinel"
      try schema.new_item(Json::object(fields).stringify()) catch {
        @zotctl.ClientError(f) => assert_true(f.reason is InputError)
      } noraise {
        _ => fail("reserved data accepted")
      }
    }
  })
}

///|
async test "bibliography preview rejects a draft whose runtime field or role was removed" {
  with_schema((client, fixture) => {
    let runtime =
      #|{"version":44,"itemTypes":[{"itemType":"book","fields":[{"field":"title"},{"field":"runtimeField"}],"creatorTypes":[{"creatorType":"runtimeRole"}]}]}
    fixture.body = @utf8.encode(runtime)
    let initial = client.schema()
    let field_draft = initial.new_item(
      "{\"itemType\":\"book\",\"runtimeField\":\"Example\"}",
    )
    let role_draft = initial.new_item(
      "{\"itemType\":\"book\",\"creators\":[{\"creatorType\":\"runtimeRole\",\"name\":\"Lab\"}]}",
    )
    let items = client.personal_library().items()
    assert_eq(items.preview_create(field_draft).after, field_draft.to_json())
    assert_eq(items.preview_create(role_draft).after, role_draft.to_json())
    fixture.version = "45"
    fixture.headers["Zotero-Schema-Version"] = "45"
    let newer =
      #|{"version":45,"itemTypes":[{"itemType":"book","fields":[{"field":"title"}],"creatorTypes":[]}]}
    fixture.body = @utf8.encode(newer)
    for draft in [field_draft, role_draft] {
      try items.preview_create(draft) catch {
        @zotctl.ClientError(f) => assert_true(f.reason is InputError)
        e => raise e
      } noraise {
        _ => fail("stale bibliography draft was accepted")
      }
    }
    assert_eq(
      fixture.requests.filter(path => path == "/api/schema").length(),
      2,
    )
  })
}

///|
async test "bibliography preview rejects structurally ambiguous runtime aliases" {
  with_schema((client, fixture) => {
    let runtime =
      #|{"version":44,"itemTypes":[{"itemType":"case","fields":[{"field":"caseName","baseField":"title"},{"field":"title"}],"creatorTypes":[]}]}
    fixture.body = @utf8.encode(runtime)
    let draft = @zotctl.NewItem::case({ "title": "Example v. Sample" })
    try client.personal_library().items().preview_create(draft) catch {
      @zotctl.ClientError(f) => {
        assert_true(f.reason is InvalidResponse)
        assert_eq(f.operation, "new_bibliography.schema")
      }
      e => raise e
    } noraise {
      _ => fail("ambiguous field mapping was accepted")
    }
    assert_eq(fixture.requests, ["/api/", "/api/schema"])
  })
}

///|
async test "dynamic bibliography validates tag numbers exactly from JSON text" {
  with_schema((client, fixture) => {
    fixture.body = b"{\"version\":44,\"itemTypes\":[{\"itemType\":\"book\",\"fields\":[{\"field\":\"title\"}],\"creatorTypes\":[]}]}"
    let schema = client.schema()
    for number in ["1.00000000000000001", "1e-999", "0.999999999999999999"] {
      let text = "{\"itemType\":\"book\",\"title\":\"Example\",\"tags\":[{\"tag\":\"one\",\"type\":\{number}}]}"
      try schema.new_item(text) catch {
        @zotctl.ClientError(f) =>
          assert_eq(f.operation, "new_bibliography.tags")
      } noraise {
        _ => fail("rounded tag number was accepted")
      }
    }
    for number in ["1.0", "10e-1", "0.0100e+002", "-0.00e9"] {
      let text = "{\"itemType\":\"book\",\"title\":\"Example\",\"tags\":[{\"tag\":\"one\",\"type\":\{number}}]}"
      ignore(schema.new_item(text))
    }
  })
}
