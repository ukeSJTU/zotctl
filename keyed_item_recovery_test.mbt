///|
async test "dynamic witness grant collisions stay out of preflight and recovery URLs" {
  for
    (recover, id_collision) in [
      (false, false),
      (false, true),
      (true, false),
      (true, true),
    ] {
    let changed = Ref(false)
    let witness = if id_collision { "WXYZ2345" } else { "FGHJ2345" }
    let secret = if id_collision { "13" } else { witness }
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345") =>
            conn.send_response(404, "Missing", extra_headers=headers)
          (Get, "/api/users/0/items?includeTrashed=1&format=versions") => {
            let entries : Map[String, Json] = Map([])
            if changed.val {
              entries[witness] = 17
            }
            keyed_versions(conn, headers, 17, entries)
          }
          (Get, "/api/users/0/items/WXYZ2345") =>
            keyed_record(
              conn,
              headers,
              13,
              17,
              { "itemType": "journalArticle", "title": "Witness" },
              key="WXYZ2345",
            )
          (Post, "/api/local/authorize") => {
            if !recover {
              changed.val = true
            }
            keyed_grant(conn, headers, key=secret)
          }
          (Patch, "/api/users/0/items/ABCD2345") if recover => {
            ignore(conn.read_all())
            changed.val = true
            conn.send_response(500, "Unknown", extra_headers=headers)
          }
          _ => fail("a colliding dynamic target must not be read")
        }
      },
      (client, requests) => {
        let plan = client
          .personal_library()
          .items()
          .patch_or_create(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
            item_type="journalArticle",
          )
        let grant = client.authorize("Fixture")
        let n = requests.length()
        let op = plan.operation()
        if recover {
          let report = op.submit(grant~)
          assert_true(report.outcome is @zotctl.KeyedItemOutcome::Unknown(_))
          assert_true(
            report.check
            is @zotctl.ItemUpdateCheck::CheckFailed(
              { reason: @zotctl.InputError, item_key: None, .. },
            ),
          )
        } else {
          try op.submit(grant~) catch {
            @zotctl.ClientError(
              { reason: @zotctl.InputError, item_key: None, .. },
            ) => ()
            e => raise e
          } noraise {
            _ => fail("colliding witness cannot prove absence for dispatch")
          }
        }
        assert_eq(op.report().dispatched, recover)
        assert_eq(
          requests.iter().filter(row => row.0 is Patch).count(),
          if recover {
            1
          } else {
            0
          },
        )
        assert_true(requests[n:].iter().all(row => !row.1.contains(secret)))
      },
    )
  }
}

///|
async test "5xx after possible save checks original key without changing unknown attribution or replaying" {
  with_anonymous_keyed_patch(
    (conn, headers, stored) => {
      stored.val = 18
      conn.send_response(
        500,
        "Fault after possible save",
        extra_headers=headers,
      )
      conn.text.write("SyntheticKeyedGrant must not be echoed")
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      assert_true(
        report.outcome
        is @zotctl.KeyedItemOutcome::Unknown(
          { reason: @zotctl.HttpError, http_status: Some(500), .. },
        ),
      )
      let check : @zotctl.ItemUpdateCheck = report.check
      assert_true(
        check is @zotctl.ItemUpdateCheck::Current(version, true, true) &&
        version.0 == 18L,
      )
      assert_true(requests.last() is Some((Get, "/api/users/0/items/ABCD2345")))
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "unique matching 412 is a version conflict and checks the same key" {
  with_anonymous_keyed_patch(
    (conn, headers, stored) => {
      stored.val = 18
      conn.send_response(412, "Fixture conflict", extra_headers=headers)
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      assert_true(
        report.outcome
        is @zotctl.KeyedItemOutcome::Conflict(
          { reason: @zotctl.Reason::VersionConflict, .. },
        ),
      )
      assert_true(
        report.check is @zotctl.ItemUpdateCheck::Current(version, true, true) &&
        version.0 == 18L,
      )
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "lost keyed receipt after save does not replay and checks the original key" {
  with_anonymous_keyed_patch(
    (conn, _, stored) => {
      stored.val = 18
      conn.close()
      raise KeyedFixtureDisconnected
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      assert_true(report.dispatched)
      assert_true(report.outcome is @zotctl.KeyedItemOutcome::Unknown(_))
      assert_true(
        report.check is @zotctl.ItemUpdateCheck::Current(version, true, true) &&
        version.0 == 18L,
      )
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "matching keyed 400 403 404 428 are definitive rejections without recovery" {
  for
    (status, expected) in [
      (400, "input"),
      (403, "readonly"),
      (404, "missing"),
      (428, "http"),
    ] {
    with_anonymous_keyed_patch(
      (conn, headers, _) => {
        conn.send_response(status, "Synthetic rejected", extra_headers=headers)
        conn.text.write("SyntheticKeyedGrant must not be echoed")
      },
      (op, grant, requests) => {
        let report = op.submit(grant~)
        guard report.outcome is @zotctl.KeyedItemOutcome::Rejected(f) else {
          fail("expected a refusal")
        }
        let actual = match f.reason {
          InputError => "input"
          ReadOnly => "readonly"
          NotFound => "missing"
          HttpError => "http"
          _ => "unexpected"
        }
        assert_eq(actual, expected)
        assert_eq(f.http_status, Some(status))
        assert_true(report.check is @zotctl.ItemUpdateCheck::NotChecked)
        assert_true(requests.last() is Some((Patch, _)))
        assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
      },
    )
  }
}

///|
async test "keyed receipt from a different instance stops without recovery" {
  with_anonymous_keyed_patch(
    (conn, headers, _) => {
      headers["Zotero-Server-ID"] = "different-instance"
      headers["Last-Modified-Version"] = "18"
      conn.send_response(204, "Different instance", extra_headers=headers)
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      assert_true(
        report.outcome
        is @zotctl.KeyedItemOutcome::Unknown(
          { reason: @zotctl.InstanceChanged, .. },
        ),
      )
      assert_true(report.check is @zotctl.ItemUpdateCheck::NotChecked)
      assert_true(requests.last() is Some((Patch, _)))
    },
  )
}

///|
async test "ambiguous keyed receipts never confirm completion or qualify 412 as a conflict" {
  for
    (status, duplicate_instance) in [
      (204, true),
      (204, false),
      (412, true),
      (412, false),
    ] {
    with_anonymous_keyed_patch(
      (conn, headers, _) => {
        if duplicate_instance {
          headers["Zotero-Server-ID"] = "keyed-fixture,keyed-fixture"
        } else if status == 412 {
          headers.remove("Zotero-Server-ID")
        }
        // The HTTP client folds repeated headers into a comma-separated value.
        headers["Last-Modified-Version"] = if duplicate_instance {
          "18"
        } else {
          "18,18"
        }
        conn.send_response(status, "Ambiguous receipt", extra_headers=headers)
      },
      (op, grant, requests) => {
        let report = op.submit(grant~)
        assert_true(
          report.outcome
          is @zotctl.KeyedItemOutcome::Unknown({ http_status: Some(code), .. }) &&
          code == status,
        )
        if duplicate_instance || status == 412 {
          assert_true(report.check is @zotctl.ItemUpdateCheck::NotChecked)
          assert_true(requests.last() is Some((Patch, _)))
        }
        assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
      },
    )
  }
}

///|
async test "keyed 503 records cooldown without replaying or making recovery bypass it" {
  with_anonymous_keyed_patch(
    (conn, headers, _) => {
      headers["Retry-After"] = "60"
      conn.send_response(503, "Cooldown", extra_headers=headers)
    },
    (op, grant, requests) => {
      let report = op.submit(grant~)
      guard report.outcome is @zotctl.KeyedItemOutcome::Unknown(f) else {
        fail("expected unknown after 503")
      }
      assert_eq(f.http_status, Some(503))
      assert_eq(f.retry_after_seconds, Some(60N))
      assert_true(report.check is @zotctl.ItemUpdateCheck::CheckFailed(_))
      assert_true(requests.last() is Some((Patch, _)))
      assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
    },
  )
}

///|
async test "unknown keyed result verifies a recovery 404 with the anchored full versions table" {
  for hidden in [false, true] {
    let sent = Ref(false)
    with_keyed_fixture(
      (req, conn, headers) => {
        match (req.meth, req.path) {
          (Get, "/api/users/0/items/ABCD2345" | "/api/users/13/items/ABCD2345") =>
            if sent.val {
              conn.send_response(404, "Not visible", extra_headers=headers)
            } else {
              keyed_record(conn, headers, 13, 17, {
                "itemType": "journalArticle",
                "title": "Old",
              })
            }
          (Get, "/api/users/13/items?includeTrashed=1&format=versions") =>
            keyed_versions(
              conn,
              headers,
              17,
              if !sent.val || hidden {
                { "ABCD2345": 17 }
              } else {
                {}
              },
            )
          (Post, "/api/local/authorize") => keyed_grant(conn, headers)
          (Patch, "/api/users/13/items/ABCD2345") => {
            ignore(conn.read_all())
            sent.val = true
            conn.send_response(500, "Possible write", extra_headers=headers)
          }
          _ =>
            conn.send_response(500, "Unexpected request", extra_headers=headers)
        }
      },
      (client, requests) => {
        let preview = client
          .personal_library()
          .items()
          .patch_or_create(
            @zotctl.ItemKey::parse("ABCD2345"),
            @zotctl.AllowItemCreation,
            @zotctl.ItemPatch::parse("{\"title\":\"New\"}"),
          )
        let grant = client.authorize("Fixture")
        let report = preview.operation().submit(grant~)
        assert_true(report.outcome is @zotctl.KeyedItemOutcome::Unknown(_))
        if hidden {
          assert_true(
            report.check
            is @zotctl.ItemUpdateCheck::CheckFailed(
              { reason: @zotctl.Reason::VersionConflict, .. },
            ),
          )
        } else {
          assert_true(report.check is @zotctl.ItemUpdateCheck::Absent)
        }
        assert_eq(requests.iter().filter(row => row.0 is Patch).count(), 1)
        assert_true(
          requests.last()
          is Some((Get, "/api/users/13/items?includeTrashed=1&format=versions")),
        )
        assert_eq(
          requests
          .iter()
          .filter(row => row.1.has_prefix("/api/users/0/"))
          .count(),
          1,
        )
      },
    )
  }
}

///|
async test "keyed diagnostics do not expose response body or credential sentinels" {
  with_anonymous_keyed_patch(
    (conn, headers, _) => {
      headers["Location"] = "http://127.0.0.1:1/FixtureLocationSentinel"
      conn.send_response(500, "FixtureReasonSentinel", extra_headers=headers)
      conn.text.write("FixtureBodySentinel SyntheticKeyedGrant")
    },
    (op, grant, _) => {
      let report = op.submit(grant~)
      guard report.outcome is @zotctl.KeyedItemOutcome::Unknown(failure) else {
        fail("expected unknown")
      }
      let diagnostic = @debug.to_string(failure)
      for
        secret in [
          "FixtureLocationSentinel", "FixtureReasonSentinel", "FixtureBodySentinel",
          "SyntheticKeyedGrant",
        ] {
        assert_false(diagnostic.contains(secret))
      }
    },
  )
}
