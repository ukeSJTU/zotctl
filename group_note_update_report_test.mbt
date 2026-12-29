///|
fn replacement_failure(code : Int32) -> Json {
  {
    "successful": {},
    "success": {},
    "unchanged": {},
    "failed": {
      "0": {
        "key": "ABCD2345",
        "code": Json::number(code.to_double()),
        "message": "ServiceMarker",
      },
    },
  }
}

///|
fn assert_group_update_failure(
  f : @zotctl.Failure,
  status : Int32?,
) -> Unit raise {
  assert_eq(f.operation, "notes.update")
  assert_eq(f.http_status, status)
  assert_true(f.item_key is None && f.retry_after_seconds is None)
  for
    marker in [
      "Secret1234", "ServiceMarker", "BeforeMarker", "AfterMarker", "LocationMarker",
    ] {
    assert_false("\{Repr(f)}".contains(marker))
  }
}

///|
fn check_unconfirmed_group_update(
  info : @zotctl.UnconfirmedNoteUpdate,
  instance : String,
  status : Int32?,
) -> Unit raise {
  assert_eq(info.index, 0)
  assert_eq(info.server_id.0, instance)
  assert_true(info.library is Group(id) && id.0 == 9007199254740993L)
  assert_eq(info.key.0, "ABCD2345")
  assert_eq(info.version.0, 9007199254740993L)
  assert_group_update_failure(info.failure, status)
}

///|
enum GroupUpdatePostReply {
  Report(Json)
  Refusal(Int32, String)
  Truncated
}

///|
enum GroupUpdateDisposition {
  Acknowledged(Int64)
  Deleted
  RejectedWith(Int32, (@zotctl.Reason) -> Bool)
  UnknownWith(Int32, (@zotctl.Reason) -> Bool, Bool)
}

///|
fn check_group_update_disposition(
  saved : @zotctl.NoteUpdateOutcome?,
  expected : GroupUpdateDisposition,
  instance : String,
  name : String,
) -> Unit raise {
  match (expected, saved) {
    (Acknowledged(version), Some(Updated(v))) => assert_eq(v.0, version)
    (Deleted, Some(NotFound)) => ()
    (RejectedWith(status, reason), Some(Rejected(f))) => {
      assert_group_update_failure(f, Some(status))
      assert_true(reason(f.reason))
    }
    (UnknownWith(status, reason, checked), Some(Unknown(info))) => {
      check_unconfirmed_group_update(info, instance, Some(status))
      assert_true(reason(info.failure.reason))
      if checked {
        guard info.check is Current(c) else {
          fail("missing read-back for \{name}")
        }
        assert_eq(c.version.0, 9007199254740997L)
        assert_true(c.same_parent && !c.matches_before && c.matches_after)
      } else {
        assert_true(info.check is NotChecked)
      }
    }
    _ => fail("unexpected update disposition for \{name}")
  }
}

///|
async test "group Notes::update validates report library and retains dispatch evidence without replay" {
  let instance = "group-replacement-disposition"
  let group = "9007199254740993"
  let path = replacement_items_path(group)
  let detail = path + "/ABCD2345"
  let parent = Some("EFGH2345")
  let normalized = replacement_note("Normalized", parent)
  let invalid_report : GroupUpdateDisposition = UnknownWith(
    200,
    r => r is InvalidResponse,
    true,
  )
  let cases : Array[(String, GroupUpdatePostReply, GroupUpdateDisposition)] = [
    // These two reports differ only in their group number.
    (
      "matching-group",
      Report(replacement_success(group, 9007199254740994L, normalized)),
      Acknowledged(9007199254740994L),
    ),
    (
      "foreign-group",
      Report(replacement_success("7", 9007199254740994L, normalized)),
      invalid_report,
    ),
    (
      "personal",
      Report(replacement_success("personal", 9007199254740994L, normalized)),
      invalid_report,
    ),
    (
      "wrong-parent",
      Report(
        replacement_success(
          group,
          9007199254740994L,
          replacement_note("Normalized", Some("QRST2345")),
        ),
      ),
      invalid_report,
    ),
    (
      "version-above-library",
      Report(replacement_success(group, 9007199254740996L, normalized)),
      invalid_report,
    ),
    ("position-404", Report(replacement_failure(404)), Deleted),
    (
      "whole-412",
      Refusal(412, instance),
      RejectedWith(412, r => r is InstanceChanged),
    ),
    ("whole-403", Refusal(403, instance), RejectedWith(403, r => r is ReadOnly)),
    (
      "foreign-412",
      Refusal(412, "foreign"),
      UnknownWith(412, r => r is InstanceChanged, false),
    ),
    ("truncated", Truncated, UnknownWith(200, r => r is Connection, true)),
  ]
  for (name, reply, expected) in cases {
    let mut posted = false
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Get {
          assert_eq(req.path, detail)
          note_detail(
            conn,
            replacement_note(
              if posted {
                "AfterMarker"
              } else {
                "BeforeMarker"
              },
              parent,
            ),
            version=if posted { 9007199254740997L } else { 9007199254740993L },
            library=write_library(group),
            instance=Some(instance),
          )
        } else {
          assert_true(req.meth is Post && !posted)
          assert_eq(req.path, path)
          posted = true
          match reply {
            Report(report) =>
              write_note_update_report(
                conn,
                report,
                version="9007199254740995",
                id=instance,
              )
            Refusal(status, origin) => {
              conn.send_response(status, "ServiceMarker", extra_headers={
                "Zotero-Server-ID": origin,
                "Location": "http://127.0.0.1:1/LocationMarker",
              })
              conn.text.write("ServiceMarker AfterMarker Secret1234")
            }
            Truncated => {
              conn.send_response(200, "Report", extra_headers={
                "Zotero-Server-ID": instance,
                "Last-Modified-Version": "9007199254740995",
                "Content-Length": "999",
              })
              conn.text.write("ServiceMarker")
              conn.flush_partial_data()
              conn.close()
            }
          }
        }
      },
      (client, requests, _) => {
        let notes = replacement_library(client, group).notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html("AfterMarker"),
        )
        let grant = client.authorize("Disposition fixture")
        let op = notes.update(preview)
        requests.clear()
        let result = Ok(op.submit(grant)) catch { e => Err(e) }
        match (expected, result) {
          (RejectedWith(status, reason), Err(@zotctl.ClientError(f))) => {
            assert_group_update_failure(f, Some(status))
            assert_true(reason(f.reason))
          }
          (RejectedWith(_, _), _) =>
            fail("expected whole-request refusal for \{name}")
          (_, Ok(outcome)) =>
            check_group_update_disposition(
              Some(outcome),
              expected,
              instance,
              name,
            )
          _ => fail("unexpected submission error for \{name}")
        }
        let checked = expected is UnknownWith(_, _, true)
        assert_eq(
          requests.map(r => r.path),
          if checked {
            ["/api/", detail, path, "/api/", detail]
          } else {
            ["/api/", detail, path]
          },
        )
        requests.clear()
        check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=outcome => {
          check_group_update_disposition(outcome, expected, instance, name)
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
enum GroupUpdateDetailReply {
  Detail(String, Json)
  MissingDetail(Map[@http.CaseInsensitiveString, String])
}

///|
enum GroupUpdateReadback {
  CurrentFields(Bool, Bool, Bool)
  MissingPath
  NoEvidence
}

///|
enum GroupUpdateRecovery {
  ConflictCheck(GroupUpdateReadback)
  UnknownCheck(GroupUpdateReadback)
}

///|
fn check_group_update_recovery(
  outcome : @zotctl.NoteUpdateOutcome?,
  expected : GroupUpdateRecovery,
  instance : String,
  name : String,
) -> Unit raise {
  let (expected_check, check) = match (expected, outcome) {
    (ConflictCheck(expected_check), Some(VersionConflict(check))) =>
      (expected_check, check)
    (UnknownCheck(expected_check), Some(Unknown(info))) => {
      check_unconfirmed_group_update(info, instance, Some(200))
      assert_true(info.failure.reason is InvalidResponse)
      (expected_check, info.check)
    }
    _ => fail("recovery changed the disposition for \{name}")
  }
  match (expected_check, check) {
    (MissingPath, Missing) | (NoEvidence, NotChecked) => ()
    (CurrentFields(same_parent, matches_before, matches_after), Current(c)) => {
      assert_eq(c.version.0, 9007199254740997L)
      assert_eq(c.same_parent, same_parent)
      assert_eq(c.matches_before, matches_before)
      assert_eq(c.matches_after, matches_after)
    }
    _ => fail("incorrect recovery evidence for \{name}")
  }
}

///|
async test "group Notes::update checks only the original detail without attributing matching content" {
  let instance = "group-replacement-recovery"
  let group = "9007199254740993"
  let path = replacement_items_path(group)
  let detail = path + "/ABCD2345"
  let parent = Some("EFGH2345")
  let before = "BeforeMarker"
  let after = "AfterMarker"
  let moved = Some("QRST2345")
  let unchanged_note = replacement_note(before, parent)
  let matching_note = replacement_note(after, parent)
  let moved_note = replacement_note(after, moved)
  // The wrong parent forces reconciliation independently of the report library.
  let own_report = replacement_success(group, 9007199254740994L, moved_note)
  let foreign_report = replacement_success("7", 9007199254740994L, moved_note)
  let conflict = replacement_failure(412)
  let own_detail : GroupUpdateDetailReply = Detail(group, matching_note)
  let foreign_detail : GroupUpdateDetailReply = Detail("7", matching_note)
  let matching_404 : GroupUpdateDetailReply = MissingDetail({
    "Zotero-Server-ID": instance,
  })
  let bare_404 : GroupUpdateDetailReply = MissingDetail({})
  let cases : Array[(String, Json, GroupUpdateDetailReply, GroupUpdateRecovery)] = [
    (
      "own report and detail",
      own_report,
      own_detail,
      UnknownCheck(CurrentFields(true, false, true)),
    ),
    (
      "foreign report and own detail",
      foreign_report,
      own_detail,
      UnknownCheck(CurrentFields(true, false, true)),
    ),
    (
      "own report and foreign detail",
      own_report,
      foreign_detail,
      UnknownCheck(NoEvidence),
    ),
    (
      "foreign report and detail",
      foreign_report,
      foreign_detail,
      UnknownCheck(NoEvidence),
    ),
    (
      "conflict with old body",
      conflict,
      Detail(group, unchanged_note),
      ConflictCheck(CurrentFields(true, true, false)),
    ),
    (
      "conflict with moved note",
      conflict,
      Detail(group, moved_note),
      ConflictCheck(CurrentFields(false, false, true)),
    ),
    (
      "conflict with matching 404",
      conflict,
      matching_404,
      ConflictCheck(MissingPath),
    ),
    ("conflict with bare 404", conflict, bare_404, ConflictCheck(NoEvidence)),
    (
      "unknown with matching 404",
      own_report,
      matching_404,
      UnknownCheck(MissingPath),
    ),
    ("unknown with bare 404", own_report, bare_404, UnknownCheck(NoEvidence)),
  ]
  for (name, report, readback, expected) in cases {
    let mut dispatched = false
    with_note_update_service(
      (req, _, conn) => {
        if req.meth is Get {
          assert_eq(req.path, detail)
          if !dispatched {
            note_detail(
              conn,
              unchanged_note,
              library=write_library(group),
              version=9007199254740993L,
              instance=Some(instance),
            )
          } else {
            match readback {
              Detail(library, note) =>
                note_detail(
                  conn,
                  note,
                  library=write_library(library),
                  version=9007199254740997L,
                  instance=Some(instance),
                )
              MissingDetail(headers) =>
                conn.send_response(404, "Missing", extra_headers=headers)
            }
          }
        } else {
          assert_true(req.meth is Post && !dispatched)
          assert_eq(req.path, path)
          dispatched = true
          write_note_update_report(
            conn,
            report,
            version="9007199254740995",
            id=instance,
          )
        }
      },
      (client, requests, _) => {
        let notes = replacement_library(client, group).notes()
        let preview = notes.preview_update(
          @zotctl.ItemKey::parse("ABCD2345"),
          Html(after),
        )
        let grant = client.authorize("Recovery fixture")
        let op = notes.update(preview)
        requests.clear()
        let result = op.submit(grant)
        check_group_update_recovery(Some(result), expected, instance, name)
        assert_eq(requests.map(r => r.path), [
          "/api/", detail, path, "/api/", detail,
        ])
        requests.clear()
        check_local_note_update_refusal(op, grant, r => r is InputError, check_outcome=outcome => {
          check_group_update_recovery(outcome, expected, instance, name)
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
