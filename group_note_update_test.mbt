///|
async fn check_local_note_update_refusal(
  operation : @zotctl.NoteUpdateOperation,
  grant : @zotctl.Authorization,
  matches_reason : (@zotctl.Reason) -> Bool,
  check_outcome~ : (@zotctl.NoteUpdateOutcome?) -> Unit raise = outcome => {
    assert_true(outcome is None)
  },
) -> Unit {
  check_outcome(operation.outcome())
  let failure = expect_failure(() => ignore(operation.submit(grant)))
  check_note_failure(
    failure,
    matches_reason,
    operation="notes.update",
    status=None,
    key=None,
  )
  check_outcome(operation.outcome())
}

///|
async test "Notes::update never submits a group preview through a personal notes handle" {
  let instance = "group-update-guard-fixture"
  let target_key = "ABCD2345"
  let old : Json = {
    "itemType": "note",
    "note": "OldMarker",
    "parentItem": "EFGH2345",
    "deleted": false,
  }
  for secret in ["SyntheticGrant", target_key] {
    let mut allow_write = false
    with_note_update_service(
      (req, body, conn) => {
        if req.meth is Get {
          let library : Json = match req.path {
            "/api/users/0/items/ABCD2345" => { "type": "user", "id": 7 }
            "/api/groups/7/items/ABCD2345" => { "type": "group", "id": 7 }
            "/api/groups/8/items/ABCD2345" => { "type": "group", "id": 8 }
            _ => fail("unexpected update fixture read route")
          }
          note_detail(conn, old, library~, instance=Some(instance))
        } else {
          assert_true(allow_write && req.meth is Post)
          assert_eq(req.path, "/api/users/0/items")
          assert_eq(req.headers.get("Zotero-Server-ID"), Some(instance))
          assert_true(req.headers.get("Zotero-API-Key") == Some(secret))
          assert_eq(@json.parse(@utf8.decode(body)), [
            { "key": "ABCD2345", "version": 7, "note": "<p>DraftMarker</p>" },
          ])
          write_note_update_report(
            conn,
            {
              "success": { "0": "ABCD2345" },
              "successful": {
                "0": {
                  "key": "ABCD2345",
                  "version": 8,
                  "library": { "type": "user", "id": 7 },
                  "data": {
                    "itemType": "note",
                    "note": "<p>DraftMarker</p>",
                    "parentItem": "EFGH2345",
                  },
                },
              },
              "unchanged": {},
              "failed": {},
            },
            id=instance,
          )
        }
      },
      (client, requests, url) => {
        let personal = client.personal_library().notes()
        let group = client.group_library(@zotctl.GroupId::parse("7")).notes()
        let other_group = client
          .group_library(@zotctl.GroupId::parse("8"))
          .notes()
        let key = @zotctl.ItemKey::parse(target_key)
        let personal_preview = personal.preview_update(key, Text("DraftMarker"))
        let group_preview = group.preview_update(key, Text("DraftMarker"))
        let other_preview = other_group.preview_update(key, Text("DraftMarker"))
        assert_true(personal_preview.library is Personal)
        assert_true(group_preview.library is Group(id) && id.0 == 7L)
        assert_true(other_preview.library is Group(id) && id.0 == 8L)
        for preview in [personal_preview, group_preview, other_preview] {
          assert_eq(preview.key.0, target_key)
          assert_eq(preview.server_id.0, instance)
          assert_eq(preview.version.0, 7L)
          assert_eq(preview.parent.map(k => k.0), Some("EFGH2345"))
          assert_eq(preview.before, "OldMarker")
          assert_eq(preview.after, "<p>DraftMarker</p>")
          assert_true(preview.changed)
        }
        let grant = client.authorize("Isolated update fixture")
        assert_false(grant.remember)
        requests.clear()
        let wrong = personal.update(group_preview)
        check_local_note_update_refusal(wrong, grant, reason => {
          reason is LibraryMismatch
        })
        assert_true(requests.is_empty())
        if secret == target_key {
          return
        }
        with_note_update_service(
          (_, _, _) => fail("mismatched preview must not reach another service"),
          (foreign, foreign_requests, foreign_url) => {
            assert_true(foreign_url != url)
            let foreign_grant = foreign.authorize("Other isolated service")
            assert_eq(foreign_grant.server_id.0, instance)
            foreign_requests.clear()
            check_local_note_update_refusal(wrong, foreign_grant, reason => {
              reason is LibraryMismatch
            })
            assert_true(requests.is_empty() && foreign_requests.is_empty())
          },
          id=() => instance,
        )
        allow_write = true
        let correct = personal.update(personal_preview)
        assert_true(
          correct.submit(grant) is Updated(version) && version.0 == 8L,
        )
        assert_true(correct.outcome() is Some(Updated(_)))
        assert_eq(requests.map(req => req.path), [
          "/api/", "/api/users/0/items/ABCD2345", "/api/users/0/items",
        ])
        allow_write = false
        requests.clear()
        check_local_note_update_refusal(wrong, grant, reason => {
          reason is LibraryMismatch
        })
        assert_true(requests.is_empty())
      },
      id=() => instance,
      secret~,
    )
  }
}

///|
fn replacement_library(
  client : @zotctl.Client,
  id : String,
) -> @zotctl.Library raise {
  if id == "personal" {
    client.personal_library()
  } else {
    client.group_library(@zotctl.GroupId::parse(id))
  }
}

///|
fn replacement_items_path(id : String) -> String {
  if id == "personal" {
    "/api/users/0/items"
  } else {
    "/api/groups/\{id}/items"
  }
}

///|
async test "Notes::update rejects every different library before the grant or transport" {
  let instance = "group-replacement-binding"
  let ids = ["personal", "7", "9007199254740993"]
  let mut active = "personal"
  with_note_update_service(
    (req, _, conn) => {
      if req.meth is Get {
        assert_eq(req.path, replacement_items_path(active) + "/ABCD2345")
        note_detail(
          conn,
          { "itemType": "note", "note": "Original", "parentItem": "EFGH2345" },
          library=write_library(active),
          instance=Some(instance),
        )
      } else {
        assert_eq(req.path, replacement_items_path("7"))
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
      }
    },
    (client, requests, _) => {
      let libraries = ids.map(id => replacement_library(client, id))
      let previews = []
      for i, library in libraries {
        active = ids[i]
        previews.push(
          library
          .notes()
          .preview_update(
            @zotctl.ItemKey::parse("ABCD2345"),
            Html("Replacement"),
          ),
        )
      }
      let grant = client.authorize("Same-library fixture")
      with_note_update_service(
        (_, _, _) => fail("no foreign-service requests expected"),
        (foreign, foreign_requests, _) => {
          let collision = foreign.authorize("Colliding key fixture")
          foreign_requests.clear()
          requests.clear()
          for i, library in libraries {
            for j, preview in previews {
              if i == j {
                continue
              }
              let op = library.notes().update(preview)
              assert_true(requests.is_empty())
              check_local_note_update_refusal(op, grant, r => {
                r is LibraryMismatch
              })
              check_local_note_update_refusal(op, collision, r => {
                r is LibraryMismatch
              })
            }
          }
          let group = libraries[1].notes().update(previews[1])
          check_local_note_update_refusal(group, collision, r => r is InputError)
          assert_true(requests.is_empty() && foreign_requests.is_empty())
        },
        secret="ABCD2345",
        id=() => instance,
      )
      active = "7"
      let op = libraries[1].notes().update(previews[1])
      assert_true(op.submit(grant) is Unchanged)
      requests.clear()
      check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=outcome => {
        assert_true(outcome is Some(Unchanged))
      })
      let wrong = libraries[2].notes().update(previews[1])
      let same = libraries[2].notes().update(previews[2])
      check_local_note_update_refusal(wrong, grant, r => r is LibraryMismatch)
      check_local_note_update_refusal(same, grant, r => r is AuthRequired)
      assert_true(requests.is_empty())
    },
    id=() => instance,
  )
}

///|
async test "Notes::update protects exact and embedded group grant keys before service and use checks" {
  for secret in ["9007199254740993", "199254"] {
    let instance = "group-replacement-collision"
    let mut detail_library = "9007199254740993"
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Get {
          assert_eq(
            req.path,
            replacement_items_path(detail_library) + "/ABCD2345",
          )
          note_detail(
            conn,
            { "itemType": "note", "note": "Original" },
            library=write_library(detail_library),
            instance=Some(instance),
          )
        } else {
          assert_eq(req.path, replacement_items_path("personal"))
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
        }
      },
      (client, requests, _) => {
        let notes = replacement_library(client, detail_library).notes()
        let key = @zotctl.ItemKey::parse("ABCD2345")
        let preview = notes.preview_update(key, Html("Replacement"))
        let grant = client.authorize("Colliding group ID fixture")
        let op = notes.update(preview)
        requests.clear()
        with_note_update_service((_, _, _) => fail("wrong service contacted"), (
          foreign,
          foreign_requests,
          _,
        ) => {
          let wrong = replacement_library(foreign, detail_library)
            .notes()
            .update(preview)
          check_local_note_update_refusal(wrong, grant, r => r is InputError)
          assert_true(foreign_requests.is_empty())
        })
        check_local_note_update_refusal(op, grant, r => r is InputError)
        assert_true(requests.is_empty())
        detail_library = "personal"
        let personal = client.personal_library().notes()
        let safe = personal.update(
          personal.preview_update(key, Html("Replacement")),
        )
        assert_true(safe.submit(grant) is Unchanged)
        requests.clear()
        check_local_note_update_refusal(op, grant, r => r is InputError)
        assert_true(requests.is_empty())
      },
      secret~,
      id=() => instance,
    )
  }
}

///|
async test "Notes::update rejects another service or instance for the same group without requests" {
  let mut instance = "group-replacement-service-binding"
  with_note_update_service(
    (_, _, conn) => {
      note_detail(
        conn,
        { "itemType": "note", "note": "Original" },
        library=write_library("7"),
        instance=Some(instance),
      )
    },
    (client, requests, url) => {
      let notes = replacement_library(client, "7").notes()
      let preview = notes.preview_update(
        @zotctl.ItemKey::parse("ABCD2345"),
        Html("Replacement"),
      )
      with_note_update_service(
        (_, _, _) => fail("wrong service contacted"),
        (foreign, foreign_requests, _) => {
          let wrong_service = foreign.authorize(
            "Same instance at a different port",
          )
          foreign_requests.clear()
          requests.clear()
          let op = notes.update(preview)
          check_local_note_update_refusal(op, wrong_service, r => {
            r is InstanceChanged
          })
          assert_true(requests.is_empty() && foreign_requests.is_empty())
        },
        id=() => instance,
      )
      instance = "group-replacement-new-instance"
      let other = @zotctl.Client::new(base_url=url)
      let wrong_instance = other.authorize(
        "Different instance at the same port",
      )
      requests.clear()
      let op = notes.update(preview)
      check_local_note_update_refusal(op, wrong_instance, r => {
        r is InstanceChanged
      })
      assert_true(requests.is_empty())
    },
    id=() => instance,
  )
}
