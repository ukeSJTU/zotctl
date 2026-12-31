///|
async fn with_trash_write_batch(
  keys : Array[String],
  observe : async (
    @zotctl.Client,
    Array[Array[String]],
    Array[(@http.RequestMethod, String)],
  ) -> Unit,
  failed_reply_for? : String,
  merge_source? : String,
  later_grant_key? : String,
  missing_on_post? : String,
  stale_receipt_for? : String,
  first_grant_key? : String,
  observe_url? : (String) -> Unit,
  root_retry_after? : () -> String?,
) -> Unit {
  let versions : Map[String, Int32] = Map([])
  let library_version = Ref(20)
  let direct : Set[String] = Set([])
  let merge_cleaned = Ref(false)
  for key in keys {
    versions[key] = 17
    direct.insert(key)
  }
  let batches = []
  fn data(key : String) -> Json {
    let fields : Map[String, Json] = {
      "tags": Json::array([]),
      "relations": Json::object(Map([])),
    }
    if key == "PPPP2345" {
      fields["itemType"] = Json::string("journalArticle")
      fields["title"] = Json::string("Parent")
      fields["creators"] = Json::array([])
    } else {
      fields["itemType"] = Json::string("note")
      fields["note"] = Json::string("<p>Retained</p>")
    }
    if key == "NATE2345" {
      fields["parentItem"] = Json::string("PPPP2345")
    } else {
      fields["collections"] = Json::array([])
    }
    if direct.contains(key) {
      fields["deleted"] = Json::boolean(true)
    }
    if merge_source == Some(key) && !merge_cleaned.val {
      fields["relations"] = {
        "dc:replaces": "http://zotero.org/groups/7/items/PPPP2345",
      }
    }
    Json::object(fields)
  }
  with_keyed_fixture(
    observe_url?,
    root_retry_after?,
    (req, conn, headers) => {
      match (req.meth, req.path) {
        (Get, "/api/groups/7/items?includeTrashed=1&format=versions") =>
          keyed_versions(
            conn,
            headers,
            library_version.val,
            Map::from_iter(
              versions
              .iter()
              .map(pair => (pair.0, Json::number(pair.1.to_double()))),
            ),
          )
        (Get, [.. "/api/groups/7/items/", .. tail]) => {
          let key = tail.to_owned()
          keyed_record(
            conn,
            headers,
            7,
            versions[key],
            data(key),
            group=true,
            key~,
          )
        }
        (Post, "/api/local/authorize") =>
          if batches.is_empty() {
            keyed_grant(conn, headers, key?=first_grant_key)
          } else {
            keyed_grant(conn, headers, key?=later_grant_key)
          }
        (Post, "/api/groups/7/items") => {
          assert_eq(
            req.headers.get("If-Unmodified-Since-Version"),
            Some(library_version.val.to_string()),
          )
          guard @json.parse(conn.text.read_all()) is Array(changes) else {
            fail("expected array")
          }
          assert_true(changes.length() > 0 && changes.length() <= 50)
          let submitted = []
          let successful : Map[String, Json] = Map([])
          let success : Map[String, Json] = Map([])
          let failed : Map[String, Json] = Map([])
          for n, change in changes {
            guard change is { "key": String(key), .. } else {
              fail("expected key")
            }
            assert_eq(change, {
              "key": key,
              "version": versions[key],
              "deleted": false,
            })
            assert_true(direct.contains(key))
            submitted.push(key)
            if missing_on_post == Some(key) {
              versions.remove(key)
              direct.remove(key)
              library_version.val += 1
              failed[n.to_string()] = {
                "key": key,
                "code": 404,
                "message": "Synthetic removal",
              }
              continue
            }
            direct.remove(key)
            library_version.val += 1
            versions[key] = library_version.val
            if key == "PPPP2345" && merge_source is Some(source) {
              merge_cleaned.val = true
              library_version.val += 1
              versions[source] = library_version.val
            }
            if failed_reply_for == Some(key) {
              failed[n.to_string()] = {
                "key": key,
                "code": 400,
                "message": "Synthetic receipt construction error",
              }
            } else {
              success[n.to_string()] = Json::string(key)
              successful[n.to_string()] = {
                "key": key,
                "version": if stale_receipt_for == Some(key) {
                  18
                } else {
                  versions[key]
                },
                "library": { "type": "group", "id": 7 },
                "data": data(key),
              }
            }
          }
          batches.push(submitted)
          headers["Last-Modified-Version"] = library_version.val.to_string()
          conn.send_response(200, "Saved", extra_headers=headers)
          conn.text.write(
            (
              {
                "success": Json::object(success),
                "successful": Json::object(successful),
                "unchanged": {},
                "failed": Json::object(failed),
              } : Json).stringify(),
          )
        }
        _ => fail("unexpected batch request: \{req.path}")
      }
    },
    (client, requests) => observe(client, batches, requests),
  )
}

///|
async test "receipt and readback versions colliding with a grant are marked for redaction" {
  let keys = ["AAAAAAAA", "BBBBBBBB", "CCCCCCCC"]
  with_trash_write_batch(
    keys,
    first_grant_key="2",
    failed_reply_for="BBBBBBBB",
    stale_receipt_for="CCCCCCCC",
    (client, _, _) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let op = items.restore_many(keys.map(@zotctl.ItemKey::parse)).operation()
      let report = op.submit(authorize=() => client.authorize("Fixture"))
      assert_true(report.entries[0].outcome is Updated(v) && v.0 == 21L)
      assert_true(
        report.entries[1].check is Current(v, true, true) && v.0 == 22L,
      )
      assert_true(
        report.entries[2].check is Current(v, true, true) && v.0 == 23L,
      )
      guard op.report_redactions() is Some(mask) else {
        fail("receipt and readback versions must be masked")
      }
      assert_eq(mask.entry_indices.iter().to_array(), [0, 1, 2])
    },
  )
}

///|
async test "independent authorization discovery hides historical cooldown and preserves the first batch" {
  let keys = trash_batch_keys("PPPP2345", "NATE2345")
  let url = Ref("")
  let next_prompt = Ref(false)
  with_trash_write_batch(
    keys,
    first_grant_key="99",
    observe_url=value => url.val = value,
    root_retry_after=() => if next_prompt.val { Some("99") } else { None },
    (client, batches, requests) => {
      let op = client
        .group_library(@zotctl.GroupId::parse("7"))
        .items()
        .restore_many(keys.map(@zotctl.ItemKey::parse))
        .operation()
      let report = op.submit(authorize=() => {
        if batches.is_empty() {
          client.authorize("Fixture")
        } else {
          next_prompt.val = true
          let peer = @zotctl.Client::new(base_url=url.val)
          peer.authorize("Independent fixture") catch {
            @zotctl.ClientError(f) as err => {
              assert_eq(f.http_status, Some(429))
              assert_eq(f.retry_after_seconds, None)
              raise err
            }
            e => raise e
          }
        }
      })
      assert_true(report.entries[0].outcome is Updated(_))
      assert_true(report.entries[50].outcome is NotAttempted)
      assert_true(report.stopped is Some(f) && f.retry_after_seconds is None)
      assert_eq(batches.length(), 1)
      let count = requests.length()
      try @zotctl.Client::new(base_url=url.val).server_info() catch {
        @zotctl.ClientError(f) => assert_eq(f.retry_after_seconds, None)
        e => raise e
      } noraise {
        _ => fail("independent observation must remain blocked")
      }
      assert_eq(requests.length(), count)
    },
  )
}

///|
async test "a receipt below the dispatch library version cannot confirm that item" {
  let keys = ["FILL2345", "FILL2346"]
  with_trash_write_batch(keys, stale_receipt_for=keys[0], (client, batches, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let op = items.restore_many(keys.map(@zotctl.ItemKey::parse)).operation()
    let report = op.submit(authorize=() => client.authorize("Fixture"))
    assert_true(report.entries[0].outcome is Unknown(_))
    assert_true(report.entries[0].check is Current(_, true, true))
    assert_true(report.entries[1].outcome is Updated(_))
    assert_eq(batches, [keys])
  })
}

///|
fn trash_batch_keys(first : String, last : String) -> Array[String] {
  [first, ..[ for i in 0..<49 => "FILL23\{2 + i / 8}\{2 + i % 8}" ], last]
}

///|
async test "restoring the child's direct flag leaves it inherited under the untouched trashed parent" {
  let keys = ["PPPP2345", "NATE2345"]
  with_trash_write_batch(keys, (client, batches, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let child = @zotctl.ItemKey::parse("NATE2345")
    let plan = items.restore(child)
    assert_true(
      plan.entries[0].was_deleted && plan.entries[0].parent_was_deleted,
    )
    let outcome = plan
      .operation()
      .submit(authorize=() => client.authorize("Fixture"))
    assert_true(outcome.entries[0].outcome is Updated(_))
    let again = items.restore(child)
    assert_true(again.entries[0].disposition is InheritedOnly)
    let skipped = again.operation().submit()
    assert_true(skipped.entries[0].outcome is Unchanged)
    assert_false(skipped.dispatched)
    assert_eq(batches, [["NATE2345"]])
  })
}

///|
async test "restore distinguishes observed parent trash from selected parent's proposed flag" {
  let keys = ["NATE2345", "PPPP2345"]
  with_trash_write_batch(keys, (client, batches, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let selection = keys.map(@zotctl.ItemKey::parse)
    let one = items.restore(selection[0])
    assert_true(one.entries[0].parent_was_deleted)
    assert_eq(one.entries[0].parent_will_be_deleted, None)
    let both = items.restore_many(selection)
    assert_true(both.entries[0].parent_was_deleted)
    assert_eq(both.entries[0].parent_will_be_deleted, Some(false))
    assert_true(batches.is_empty())
  })
}

///|
async test "restore splits 51 changes at 50 and advances confirmed parent evidence" {
  let keys = trash_batch_keys("PPPP2345", "NATE2345")
  with_trash_write_batch(keys, (client, batches, requests) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let preview = items.restore_many(keys.map(@zotctl.ItemKey::parse))
    assert_true(preview.entries[50].parent_was_deleted)
    let report = preview
      .operation()
      .submit(authorize=() => client.authorize("Fixture"))
    assert_eq(batches.map(batch => batch.length()), [50, 1])
    assert_eq(batches[0][0], "PPPP2345")
    assert_eq(batches[1], ["NATE2345"])
    assert_true(report.entries.iter().all(row => row.outcome is Updated(_)))
    assert_eq(
      requests.iter().filter(pair => pair.1 == "/api/local/authorize").count(),
      2,
    )
  })
}

///|
async test "restoring a child first does not advance its unmodified parent's evidence" {
  let keys = trash_batch_keys("NATE2345", "PPPP2345")
  with_trash_write_batch(keys, (client, batches, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let preview = items.restore_many(keys.map(@zotctl.ItemKey::parse))
    let report = preview
      .operation()
      .submit(authorize=() => client.authorize("Fixture"))
    assert_eq(batches[0][0], "NATE2345")
    assert_eq(batches[1], ["PPPP2345"])
    assert_true(report.entries.iter().all(row => row.outcome is Updated(_)))
  })
}

///|
async test "post-save item 400 stays unknown after readback and stops the next batch" {
  let keys = trash_batch_keys("PPPP2345", "NATE2345")
  with_trash_write_batch(keys, failed_reply_for="PPPP2345", (
    client,
    batches,
    requests,
  ) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let plan = items.restore_many(keys.map(@zotctl.ItemKey::parse))
    let report = plan
      .operation()
      .submit(authorize=() => client.authorize("Fixture"))
    assert_true(
      report.entries[0].outcome is Unknown(f) && f.http_status == Some(400),
    )
    assert_true(report.entries[0].check is Current(_, true, true))
    assert_true(report.entries[1].outcome is Updated(_))
    assert_true(report.entries[50].outcome is NotAttempted)
    assert_eq(batches.map(batch => batch.length()), [50])
    let post = requests.iter().filter(pair => pair.0 is Post).to_array()
    assert_eq(post, [
      (Post, "/api/local/authorize"),
      (Post, "/api/groups/7/items"),
    ])
    assert_eq(
      requests[requests.length() - 1],
      (Get, "/api/groups/7/items/PPPP2345"),
    )
  })
}

///|
async test "native merge-source save stops the next batch without adopting its new version" {
  let keys = trash_batch_keys("PPPP2345", "NATE2345")
  with_trash_write_batch(keys, merge_source="NATE2345", (client, batches, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let plan = items.restore_many(keys.map(@zotctl.ItemKey::parse))
    let report = plan
      .operation()
      .submit(authorize=() => client.authorize("Fixture"))
    assert_eq(batches.map(batch => batch.length()), [50])
    assert_true(report.entries[0].outcome is Updated(_))
    assert_true(report.entries[50].outcome is NotAttempted)
    assert_true(report.stopped is Some(f) && f.reason is VersionConflict)
    let child = items.get(@zotctl.ItemKey::parse("NATE2345"))
    assert_true(
      child.raw
      is { "data": { "relations": Object(relations), "deleted": True, .. }, .. } &&
      relations.is_empty(),
    )
  })
}

///|
async test "a fresh grant colliding with a previously confirmed parent masks both displayed references" {
  let keys = trash_batch_keys("PPPP2345", "NATE2345")
  with_trash_write_batch(keys, later_grant_key="PPPP2345", (client, batches, _) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let op = items.restore_many(keys.map(@zotctl.ItemKey::parse)).operation()
    let report = op.submit(authorize=() => client.authorize("Fixture"))
    assert_eq(batches.map(batch => batch.length()), [50])
    assert_true(report.entries[0].outcome is Updated(_))
    assert_true(report.entries[50].outcome is NotAttempted)
    assert_true(report.stopped is Some(f) && f.reason is InputError)
    guard op.report_redactions() is Some(mask) else { fail("expected mask") }
    assert_eq(mask.entry_indices.iter().to_array(), [0, 50])
  })
}

///|
async test "a target removed at dispatch is not recreated and other batch receipts survive" {
  let keys = ["FILL2345", "FILL2346"]
  with_trash_write_batch(keys, missing_on_post="FILL2345", (
    client,
    batches,
    requests,
  ) => {
    let items = client.group_library(@zotctl.GroupId::parse("7")).items()
    let plan = items.restore_many(keys.map(@zotctl.ItemKey::parse))
    let report = plan
      .operation()
      .submit(authorize=() => client.authorize("Fixture"))
    assert_eq(batches, [keys])
    assert_true(
      report.entries[0].outcome is Missing(f) && f.http_status == Some(404),
    )
    assert_true(report.entries[0].check is Absent)
    assert_true(report.entries[1].outcome is Updated(_))
    assert_true(requests.iter().all(pair => pair.0 is (Get | Post)))
  })
}
