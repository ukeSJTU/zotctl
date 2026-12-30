///|
async fn main {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let saved : Ref[Json?] = Ref(None)
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        let headers : @http.Headers = {
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": "44",
          "Zotero-Server-ID": "import-example",
        }
        let path = req.path
        let body : Json = match (req.meth, path) {
          (Get, "/api/") => Json::empty_object()
          (Get, "/api/schema") =>
            {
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
          (Post, "/api/local/authorize") => {
            ignore(conn.read_all())
            { "key": "SyntheticImportGrant", "remember": false }
          }
          (Post, "/api/groups/7/items") if saved.val is Some(_) => {
            assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("1"))
            assert_eq(
              req.headers.get("Zotero-API-Key"),
              Some("SyntheticImportGrant"),
            )
            assert_true(req.headers.get("Zotero-Write-Token") is None)
            let patch = @json.parse(conn.text.read_all())
            assert_eq(patch, [
              {
                "key": "DEMY2345",
                "version": 1,
                "tags": [{ "tag": "Read later" }],
              },
            ])
            guard saved.val is Some(Object(old)) &&
              old.get("data") is Some(Object(before)) else {
              fail("missing bibliography")
            }
            let data = before.copy()
            data["tags"] = [{ "tag": "Read later" }]
            let record = old.copy()
            record["version"] = Json::number(2)
            record["data"] = Json::object(data)
            let record = Json::object(record)
            saved.val = Some(record)
            headers["Last-Modified-Version"] = "2"
            {
              "successful": { "0": record },
              "success": { "0": "DEMY2345" },
              "failed": {},
              "unchanged": {},
            }
          }
          (Post, "/api/groups/7/items") => {
            assert_eq(req.headers.get("If-Unmodified-Since-Version"), Some("0"))
            assert_eq(
              req.headers.get("Zotero-API-Key"),
              Some("SyntheticImportGrant"),
            )
            assert_true(req.headers.get("Zotero-Write-Token") is Some(_))
            guard @json.parse(conn.text.read_all()) is Array([data]) else {
              fail("expected one create")
            }
            assert_true(
              data
              is {
                "itemType": "book",
                "title": "Example",
                "DOI": "10.42/example",
                "date": "2024-02",
                "creators": [
                  { "creatorType": "author", "name": "Example Institute", .. },
                ],
                ..
              },
            )
            guard data is Object(fields) else { fail("expected bibliography") }
            fields["tags"] = Json::array([])
            fields["collections"] = Json::array([])
            let record : Json = {
              "key": "DEMY2345",
              "version": 1,
              "library": { "type": "group", "id": 7 },
              "data": data,
            }
            saved.val = Some(record)
            headers["Last-Modified-Version"] = "1"
            {
              "successful": { "0": record },
              "success": { "0": "DEMY2345" },
              "failed": {},
              "unchanged": {},
            }
          }
          (Get, "/api/groups/7/items/DEMY2345") => {
            assert_true(req.headers.get("Zotero-API-Key") is None)
            let record = saved.val.unwrap()
            guard record is { "version": version, .. } else {
              fail("missing version")
            }
            headers["Last-Modified-Version"] = version.stringify()
            record
          }
          (Get, path) if path.has_prefix("/api/groups/7/items?") => {
            let version = match saved.val {
              Some({ "version": latest, .. }) => latest
              _ => Json::number(0)
            }
            headers["Last-Modified-Version"] = version.stringify()
            headers["Total-Results"] = if saved.val is Some(_) {
              "1"
            } else {
              "0"
            }
            if path.has_suffix("&format=versions") {
              if saved.val is Some(_) {
                { "DEMY2345": version }
              } else {
                Json::empty_object()
              }
            } else {
              assert_true(path.has_suffix("&includeTrashed=1"))
              match saved.val {
                Some(row) => [row]
                None => []
              }
            }
          }
          _ => fail("unexpected synthetic import request")
        }
        conn.send_response(200, "Synthetic", extra_headers=headers)
        conn.text.write(body.stringify())
        conn.end_response()
      })
    })
    let client = @sdk.Client::new(base_url="http://\{server.local_addr()}/api/")
    let library = client.group_library(@sdk.GroupId::parse("7"))
    // JSON imports use supplied CSL metadata even when a DOI is present.
    let input = @importer.ImportInput::parse(
      b"{\"id\":\"source-only\",\"type\":\"book\",\"title\":\"Example\",\"DOI\":\"10.42/example\",\"issued\":{\"date-parts\":[[2024,2]]},\"author\":[{\"literal\":\"Example Institute\"}]}",
    )
    assert_true(input.format() is CslJson)
    let plan = @importer.plan_import(library, input)
    assert_true(plan.entries() is [{ action: Create, .. }])
    let result = plan
      .operation()
      .submit(() => Some(client.authorize_import("Offline importer example")))
    guard result.entries
      is [{ write_result: Some(Created(Some(key), version)), .. }] else {
      fail("write not confirmed")
    }
    let item = library.items().get(key)
    assert_eq(item.version.0, version.0)
    assert_true(item.data is Bibliography({ doi: Some("10.42/example"), .. }))
    let append = @importer.plan_import(library, input, on_existing=Add, tags=[
      "Read later",
    ])
    assert_true(
      append.entries()
      is [
        {
          action: AddToExisting,
          addition: Some({ tags: ["Read later"], .. }),
          ..
        },
      ],
    )
    let updated = append
      .operation()
      .submit(() => Some(client.authorize_import("Offline importer example")))
    assert_true(
      updated.entries
      is [{ write_result: Some(Updated(Some(original), _)), .. }] &&
      original.0 == key.0,
    )
    let item = library.items().get(key)
    assert_true(
      item.raw
      is {
        "data": {
          "title": "Example",
          "tags": [{ "tag": "Read later", .. }],
          ..
        },
        ..
      },
    )
    let rerun = @importer.plan_import(library, input, on_existing=Add, tags=[
        "Read later",
      ])
      .operation()
      .submit(() => fail("existing DOI must not authorize"))
    assert_true(rerun.entries is [{ entry: { action: Existing, .. }, .. }])
    println(
      "Created \{key.0} from offline CSL, appended a tag and read it back; rerun was a no-op",
    )
  })
}
