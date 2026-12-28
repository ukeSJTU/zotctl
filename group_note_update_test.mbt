///|
async fn check_local_note_update_refusal(
  operation : @zotctl.NoteUpdateOperation,
  grant : @zotctl.Authorization,
  matches_reason : (@zotctl.Reason) -> Bool,
) -> Unit {
  assert_true(operation.outcome() is None)
  let failure = expect_failure(() => ignore(operation.submit(grant)))
  check_note_failure(
    failure,
    matches_reason,
    operation="notes.update",
    status=None,
    key=None,
  )
  assert_true(operation.outcome() is None)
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
        for preview in [group_preview, other_preview, personal_preview] {
          check_local_note_update_refusal(group.update(preview), grant, reason => {
            reason is InputError
          })
          assert_true(requests.is_empty())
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
