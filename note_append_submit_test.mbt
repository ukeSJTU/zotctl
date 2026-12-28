///|
const APPEND_ORIGINAL_VERSION = 9007199254740993L

///|
const APPEND_BEFORE = "<div data-schema-version=\"9\" data-citation-items=\"%5B%5D\"><p>OldMarker</p></div>"

///|
const APPEND_AFTER = "<div data-schema-version=\"9\" data-citation-items=\"%5B%5D\"><p>OldMarker</p><p>DraftMarker &amp; 新</p></div>"

///|
fn check_append_patch(
  req : @http.RequestHeader,
  body : Bytes,
  path : String,
  instance : String,
) -> Unit raise {
  assert_true(req.meth is Post)
  assert_eq(req.path, path)
  assert_eq(req.headers.get("Zotero-API-Version"), Some("3"))
  assert_eq(req.headers.get("Zotero-Server-ID"), Some(instance))
  assert_eq(req.headers.get("Zotero-API-Key"), Some("Secret1234"))
  assert_eq(req.headers.get("Content-Type"), Some("application/json"))
  assert_eq(req.headers.get("Content-Length"), Some(body.length().to_string()))
  for
    name in [
      "Zotero-Write-Token", "If-Unmodified-Since-Version", "If-Modified-Since-Version",
      "Authorization", "Cookie",
    ] {
    assert_true(req.headers.get(name) is None)
  }
  let patch = @json.parse(
    @utf8.decode(body),
    preserve_number_repr=true,
    reject_duplicate_keys=true,
  )
  guard patch is Array([Object(fields)]) && fields.length() == 3 else {
    fail("expected exactly key, version and merged note")
  }
  assert_eq(fields["key"], Json::string("ABCD2345"))
  assert_eq(fields["version"].stringify(), "9007199254740993")
  assert_eq(fields["note"], Json::string(APPEND_AFTER))
}

///|
async test "Notes::update submits an explicitly authorized append once in either selected library" {
  let instance = "append-authorized-fixture"
  for (id, parent) in [("personal", None), ("7", Some("EFGH2345"))] {
    let path = replacement_items_path(id)
    let detail = path + "/ABCD2345"
    with_note_update_service(
      (req, body, conn) => {
        if req.meth is Get {
          assert_eq(req.path, detail)
          note_detail(
            conn,
            replacement_note(APPEND_BEFORE, parent),
            version=APPEND_ORIGINAL_VERSION,
            library=write_library(id),
            instance=Some(instance),
          )
        } else {
          check_append_patch(req, body, path, instance)
          write_note_update_report(
            conn,
            replacement_success(
              id,
              9007199254740994L,
              replacement_note(APPEND_AFTER, parent),
            ),
            version="9007199254740994",
            id=instance,
          )
        }
      },
      (client, requests, _) => {
        let notes = replacement_library(client, id).notes()
        let preview = notes.preview_append(
          @zotctl.ItemKey::parse("ABCD2345"),
          Text("DraftMarker & 新"),
        )
        let op = notes.update(preview)
        assert_true(op.outcome() is None)
        check_note_requests(requests, ["/api/", detail], instance~)
        let grant = client.authorize("Synthetic append submit")
        assert_eq(requests.map(req => req.path), [
          "/api/", detail, "/api/local/authorize",
        ])
        assert_false(grant.remember)
        requests.clear()
        if id != "personal" {
          let wrong = client.personal_library().notes().update(preview)
          check_local_note_update_refusal(wrong, grant, r => {
            r is LibraryMismatch
          })
          assert_true(requests.is_empty())
        }
        assert_true(op.submit(grant) is Updated(v) && v.0 == 9007199254740994L)
        assert_true(
          op.outcome() is Some(Updated(v)) && v.0 == 9007199254740994L,
        )
        assert_eq(requests.map(req => req.path), ["/api/", detail, path])
        requests.clear()
        check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=outcome => {
          assert_true(outcome is Some(Updated(_)))
        })
        assert_true(requests.is_empty())
      },
      id=() => instance,
    )
  }
}

///|
priv enum AppendRace {
  NewerSnapshot
  DifferentBodyAtSameVersion
  PerItemConflict
  TruncatedReport
}

///|
async test "Notes::update never reapplies an append during conflict or unknown recovery" {
  let instance = "append-race-fixture"
  let group = "7"
  let path = "/api/groups/7/items"
  let detail = path + "/ABCD2345"
  let parent = Some("EFGH2345")
  for
    race in [
      NewerSnapshot,
      DifferentBodyAtSameVersion,
      PerItemConflict,
      TruncatedReport,
    ] {
    let mut different = false
    let mut posted = false
    with_note_update_service(
      (req, body, conn) => {
        if req.meth is Get {
          assert_eq(req.path, detail)
          let (stored, version) = if posted ||
            (different && race is NewerSnapshot) {
            (APPEND_AFTER, 9007199254740995L)
          } else if different {
            ("<p>Concurrent edit</p>", APPEND_ORIGINAL_VERSION)
          } else {
            (APPEND_BEFORE, APPEND_ORIGINAL_VERSION)
          }
          note_detail(
            conn,
            replacement_note(stored, parent),
            version~,
            library=write_library(group),
            instance=Some(instance),
          )
        } else {
          assert_false(posted || different || race is NewerSnapshot)
          check_append_patch(req, body, path, instance)
          posted = true
          match race {
            NewerSnapshot => fail("version conflict must not dispatch")
            DifferentBodyAtSameVersion =>
              write_note_update_report(
                conn,
                replacement_success(
                  group,
                  9007199254740994L,
                  replacement_note(APPEND_AFTER, parent),
                ),
                version="9007199254740994",
                id=instance,
              )
            PerItemConflict =>
              write_note_update_report(
                conn,
                replacement_failure(412),
                version="9007199254740995",
                id=instance,
              )
            TruncatedReport => {
              conn.send_response(200, "ResponseMarker", extra_headers={
                "Zotero-Server-ID": instance,
                "Last-Modified-Version": "9007199254740995",
                "Content-Length": "999",
              })
              conn.text.write("ResponseMarker OldMarker DraftMarker")
              conn.flush_partial_data()
              conn.close()
            }
          }
        }
      },
      (client, requests, _) => {
        let notes = client.group_library(@zotctl.GroupId::parse(group)).notes()
        let preview = notes.preview_append(
          @zotctl.ItemKey::parse("ABCD2345"),
          Text("DraftMarker & 新"),
        )
        let grant = client.authorize("Synthetic append race")
        let op = notes.update(preview)
        requests.clear()
        different = race is (NewerSnapshot | DifferentBodyAtSameVersion)
        if race is DifferentBodyAtSameVersion {
          check_local_note_update_refusal(op, grant, r => r is InvalidResponse)
          check_note_requests(requests, ["/api/", detail], instance~)
          requests.clear()
          different = false
          assert_true(
            op.submit(grant) is Updated(v) && v.0 == 9007199254740994L,
          )
          assert_eq(requests.map(req => req.path), ["/api/", detail, path])
          return
        }
        let outcome = op.submit(grant)
        let current = match (race, outcome) {
          (NewerSnapshot | PerItemConflict, VersionConflict(Current(c))) => c
          (TruncatedReport, Unknown(info)) if info.check is Current(c) => {
            assert_eq(info.index, 0)
            assert_eq(info.key.0, "ABCD2345")
            assert_eq(info.version.0, APPEND_ORIGINAL_VERSION)
            assert_eq(info.server_id.0, instance)
            assert_true(info.library is Group(id) && id.0 == 7L)
            check_note_failure(
              info.failure,
              r => r is Connection,
              operation="notes.update",
              key=None,
            )
            c
          }
          _ => fail("unexpected append recovery")
        }
        assert_eq(current.version.0, 9007199254740995L)
        assert_true(
          current.same_parent &&
          !current.matches_before &&
          current.matches_after,
        )
        assert_eq(
          requests.map(req => req.path),
          if race is NewerSnapshot {
            ["/api/", detail]
          } else {
            ["/api/", detail, path, "/api/", detail]
          },
        )
        requests.clear()
        check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=saved => {
          assert_true(
            if race is TruncatedReport {
              saved is Some(Unknown(_))
            } else {
              saved is Some(VersionConflict(_))
            },
          )
        })
        assert_true(requests.is_empty())
      },
      id=() => instance,
    )
  }
}
