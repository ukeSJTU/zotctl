///|
fn replacement_note(body : String, parent : String?) -> Json {
  let data : Map[String, Json] = {
    "itemType": "note",
    "note": Json::string(body),
  }
  if parent is Some(key) {
    data["parentItem"] = Json::string(key)
  }
  Json::object(data)
}

///|
fn replacement_success(library : String, version : Int64, data : Json) -> Json {
  {
    "successful": {
      "0": {
        "key": "ABCD2345",
        "version": Json::number(version.to_double(), repr=version.to_string()),
        "library": write_library(library),
        "data": data,
      },
    },
    "success": { "0": "ABCD2345" },
    "failed": {},
    "unchanged": {},
  }
}

///|
async test "group Notes::update posts one strict standalone or child replacement in the selected group" {
  let instance = "group-replacement-success"
  let version = 9007199254740993L
  for (group, parent) in [("7", None), ("9007199254740993", Some("EFGH2345"))] {
    let path = replacement_items_path(group)
    let detail = path + "/ABCD2345"
    with_note_update_service(
      (req, body, conn) => {
        assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
        assert_eq(req.headers.get("Zotero-Server-ID"), Some(instance))
        if req.meth is Get {
          assert_eq(req.path, detail)
          note_detail(
            conn,
            replacement_note("Original", parent),
            version~,
            library=write_library(group),
            instance=Some(instance),
          )
        } else {
          assert_true(req.meth is Post)
          assert_eq(req.path, path)
          let patch = @json.parse(
            @utf8.decode(body),
            preserve_number_repr=true,
            reject_duplicate_keys=true,
          )
          guard patch is Array([Object(fields)]) && fields.length() == 3 else {
            fail("unexpected replacement fields")
          }
          assert_eq(fields["key"], Json::string("ABCD2345"))
          assert_eq(fields["version"].stringify(), "9007199254740993")
          assert_eq(fields["note"], Json::string("<p>第二行 &amp; B</p>"))
          assert_eq(
            req.headers.get("Content-Length"),
            Some(body.length().to_string()),
          )
          assert_eq(req.headers.get("Content-Type"), Some("application/json"))
          assert_eq(req.headers.get("Zotero-API-Key"), Some("Secret1234"))
          for
            name in [
              "If-Unmodified-Since-Version", "If-Modified-Since-Version", "Zotero-Write-Token",
              "Cookie", "Authorization",
            ] {
            assert_true(req.headers.get(name) is None)
          }
          write_note_update_report(
            conn,
            replacement_success(
              group,
              9007199254740994L,
              replacement_note("Normalized", parent),
            ),
            version="9007199254740995",
            id=instance,
          )
        }
      },
      (client, requests, _) => {
        let notes = replacement_library(client, group).notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Text("第二行 & B"),
        )
        check_note_requests(requests, ["/api/", detail], instance~)
        requests.clear()
        let op = notes.update(preview)
        assert_true(op.outcome() is None && requests.is_empty())
        let grant = client.authorize("Replace a previewed fixture note")
        assert_eq(requests.map(r => r.path), ["/api/local/authorize"])
        requests.clear()
        assert_true(op.submit(grant) is Updated(v) && v.0 == 9007199254740994L)
        assert_true(
          op.outcome() is Some(Updated(v)) && v.0 == 9007199254740994L,
        )
        assert_eq(requests.map(r => r.path), ["/api/", detail, path])
        check_note_requests(
          requests.filter(r => r.meth is Get),
          ["/api/", detail],
          instance~,
        )
        requests.clear()
        check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=outcome => {
          assert_true(outcome is Some(Updated(v)) && v.0 == 9007199254740994L)
        })
        check_local_note_update_refusal(notes.update(preview), grant, r => {
          r is AuthRequired
        })
        assert_true(requests.is_empty())
      },
      id=() => instance,
    )
  }
}

///|
async test "group Notes::update validates the pre-read and preserves unspent authorization" {
  let instance = "group-replacement-preflight"
  let group = "9007199254740993"
  let detail = replacement_items_path(group) + "/ABCD2345"
  for
    mode in [
      "404", "wrong-library", "missing-instance", "body", "parent", "new-version",
      "unchanged",
    ] {
    let mut reading = "original"
    with_note_update_service(
      (req, _, conn) => {
        if req.path == replacement_items_path("personal") {
          assert_true(req.meth is Post)
          write_note_update_report(
            conn,
            {
              "successful": {},
              "success": {},
              "failed": {},
              "unchanged": { "0": "ABCD2345" },
            },
            id=instance,
          )
        } else {
          assert_true(req.meth is Get)
          if reading == "404" {
            conn.send_response(404, "Missing")
          } else {
            let library = if req.path == detail {
              if reading == "wrong-library" {
                "7"
              } else {
                group
              }
            } else {
              assert_eq(req.path, "/api/users/0/items/ABCD2345")
              "personal"
            }
            note_detail(
              conn,
              replacement_note(
                if reading == "body" {
                  "External"
                } else {
                  "Original"
                },
                Some(if reading == "parent" { "QRST2345" } else { "EFGH2345" }),
              ),
              library=write_library(library),
              version=if reading == "new-version" {
                9007199254740994L
              } else {
                9007199254740993L
              },
              instance=if reading == "missing-instance" {
                None
              } else {
                Some(instance)
              },
            )
          }
        }
      },
      (client, requests, _) => {
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let notes = replacement_library(client, group).notes()
        let preview = notes.preview_update(key, Html("Original"))
        let op = notes.update(preview)
        let grant = client.authorize("Pre-read fixture")
        requests.clear()
        reading = mode
        match (mode, Ok(op.submit(grant)) catch { e => Err(e) }) {
          (
            "404",
            Err(
              @zotctl.ClientError(
                { reason: @zotctl.Reason::NotFound, operation: "items.get", .. },
              ),
            ),
          )
          | (
            "wrong-library"
            | "missing-instance",
            Err(
              @zotctl.ClientError(
                { reason: InvalidResponse, operation: "items.get", .. },
              ),
            ),
          )
          | (
            "body"
            | "parent",
            Err(
              @zotctl.ClientError(
                { reason: InvalidResponse, operation: "notes.update", .. },
              ),
            ),
          ) => assert_true(op.outcome() is None)
          ("new-version", Ok(VersionConflict(Current(c)))) => {
            assert_eq(c.version.0, 9007199254740994L)
            assert_true(c.same_parent && c.matches_before && c.matches_after)
            assert_true(
              op.outcome() is Some(VersionConflict(Current(saved))) &&
              saved.version.0 == c.version.0,
            )
          }
          ("unchanged", Ok(Unchanged)) =>
            assert_true(op.outcome() is Some(Unchanged))
          _ => fail("unexpected pre-read disposition for \{mode}")
        }
        assert_eq(requests.map(r => r.path), ["/api/", detail])
        if mode == "new-version" || mode == "unchanged" {
          check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=outcome => {
            assert_true(
              match (mode, outcome) {
                ("unchanged", Some(Unchanged)) => true
                ("new-version", Some(VersionConflict(Current(c)))) =>
                  c.version.0 == 9007199254740994L &&
                  c.same_parent &&
                  c.matches_before &&
                  c.matches_after
                _ => false
              },
            )
          })
          assert_eq(requests.map(r => r.path), ["/api/", detail])
        }
        reading = "original"
        let personal = client.personal_library().notes()
        let safe = personal.update(
          personal.preview_update(key, Html("Replacement")),
        )
        requests.clear()
        assert_true(safe.submit(grant) is Unchanged)
        assert_eq(requests.map(r => r.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
        ])
      },
      id=() => instance,
    )
  }
}
