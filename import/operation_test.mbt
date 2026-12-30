///|
priv struct ImportWrites {
  base_url : String
  conditions : Array[String]
  tokens : Array[String]
  sizes : Array[Int32]
  mut authorizations : Int32
}

///|
fn import_fixture_key(index : Int32) -> String {
  "BATCH\{index / 64 + 2}\{index / 8 % 8 + 2}\{index % 8 + 2}"
}

///|
async fn with_import_writes(
  run : async (@sdk.Client, ImportWrites) -> Unit,
  outside_write~ : Bool = false,
  attach_doi~ : Bool = false,
  after_write? : async (Int32) -> Unit,
  on_authorize? : async (Int32) -> Unit,
  schema_version~ : () -> Int32 = () => 44,
  collide_history~ : Bool = false,
  collide_prior_result~ : Bool = false,
  personal~ : Bool = false,
  drift_after_authorize~ : Bool = false,
  history_cooldown~ : Bool = false,
  authorization_cooldown~ : Bool = false,
  throttle_discovery~ : () -> Bool = () => false,
  reject_first_create~ : Bool = false,
) -> Unit {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let rows : Array[Json] = []
  let writes : ImportWrites = {
    base_url: "http://\{server.local_addr()}/api/",
    conditions: [],
    tokens: [],
    sizes: [],
    authorizations: 0,
  }
  let mut version = 0
  let mut source_position = 0
  let mut drifted = false
  let issued : Set[String] = Set([])
  @async.with_task_group(group => {
    group.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        let headers : Map[@http.CaseInsensitiveString, String] = {
          "X-Zotero-Version": "10.0.11",
          "Zotero-API-Version": "3",
          "Zotero-Schema-Version": schema_version().to_string(),
          "Zotero-Server-ID": "batches-fixture",
        }
        let path = req.path
        let mut doc = Json::empty_object()
        if path == "/api/" {
          assert_true(req.meth is Get)
          if throttle_discovery() {
            headers["Retry-After"] = "9876543"
            conn.send_response(
              429,
              "Synthetic discovery cooldown",
              extra_headers=headers,
            )
            conn.end_response()
            return
          }
        } else if path == "/api/schema" {
          doc = {
            "version": Json::number(schema_version().to_double()),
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
        } else if path == "/api/local/authorize" {
          assert_true(req.meth is Post)
          ignore(conn.read_all())
          writes.authorizations += 1
          if authorization_cooldown && writes.authorizations == 2 {
            headers["Retry-After"] = "9876543"
            conn.send_response(
              429,
              "Synthetic authorization cooldown",
              extra_headers=headers,
            )
            conn.end_response()
            return
          }
          let key = if collide_history && writes.authorizations == 1 {
            "CRED2345"
          } else if (history_cooldown || authorization_cooldown) &&
            writes.authorizations == 1 {
            "9876543"
          } else if collide_prior_result && writes.authorizations == 2 {
            import_fixture_key(0)
          } else {
            "SyntheticBatch\{writes.authorizations}"
          }
          issued.insert(key)
          if on_authorize is Some(notify) {
            notify(writes.authorizations)
          }
          doc = { "key": Json::string(key), "remember": false }
        } else if req.meth is Post &&
          (
            path == "/api/groups/7/items" ||
            (
              personal &&
              path ==
              (if version == 0 {
                "/api/users/0/items"
              } else {
                "/api/users/17/items"
              })
            )
          ) {
          let key = req.headers.get("Zotero-API-Key").unwrap()
          assert_true(issued.contains(key))
          issued.remove(key)
          let condition = req.headers
            .get("If-Unmodified-Since-Version")
            .unwrap()
          assert_eq(condition, version.to_string())
          writes.conditions.push(condition)
          let token = req.headers.get("Zotero-Write-Token").unwrap()
          assert_true(
            token.length() >= 5 &&
            token.length() <= 32 &&
            !writes.tokens.contains(token),
          )
          writes.tokens.push(token)
          guard @json.parse(conn.text.read_all()) is Array(items) else {
            fail("expected write array")
          }
          writes.sizes.push(items.length())
          if history_cooldown && writes.sizes.length() == 2 {
            headers["Retry-After"] = "9876543"
            conn.send_response(429, "Synthetic cooldown", extra_headers=headers)
            conn.end_response()
            return
          }
          let successful = Map([])
          let keys = Map([])
          let failed : Map[String, Json] = Map([])
          for pos, item in items {
            let index = source_position
            source_position += 1
            if reject_first_create && index == 0 {
              failed[pos.to_string()] = {
                "key": "",
                "code": 422,
                "message": "Synthetic invalid item",
              }
              continue
            }
            let data = if attach_doi && version == 0 {
              guard item is Object(fields) else {
                fail("expected bibliography")
              }
              assert_false(fields.contains("DOI"))
              let saved = fields.copy()
              saved["DOI"] = Json::string("10.42/50")
              Json::object(saved)
            } else {
              assert_true(
                item is { "DOI": String(doi), .. } &&
                doi ==
                "10.42/\{if reject_first_create { index } else { version }}",
              )
              item
            }
            let key = if collide_history && version == 50 {
              "CRED2345"
            } else {
              import_fixture_key(rows.length())
            }
            version += 1
            let created : Json = {
              "key": Json::string(key),
              "version": Json::number(version.to_double()),
              "library": if personal {
                { "type": "user", "id": 17 }
              } else {
                { "type": "group", "id": 7 }
              },
              "data": data,
            }
            rows.push(created)
            successful[pos.to_string()] = created
            keys[pos.to_string()] = Json::string(key)
          }
          if outside_write && writes.sizes.length() == 1 {
            version += 1
          }
          if after_write is Some(pause) {
            pause(writes.sizes.length())
          }
          doc = {
            "successful": Json::object(successful),
            "success": Json::object(keys),
            "failed": Json::object(failed),
            "unchanged": {},
          }
        } else if path.has_prefix("/api/groups/7/items?") ||
          (
            personal &&
            (
              path.has_prefix("/api/users/0/items?") ||
              path.has_prefix("/api/users/17/items?")
            )
          ) {
          assert_true(
            req.meth is Get && req.headers.get("Zotero-API-Key") is None,
          )
          if path.has_suffix("&format=versions") {
            let table = Map([])
            for row in rows {
              guard row is { "key": String(key), "version": version, .. } else {
                fail("invalid fixture row")
              }
              table[key] = version
            }
            doc = Json::object(table)
          } else {
            assert_true(path.has_suffix("&includeTrashed=1"))
            doc = Json::array(rows)
          }
        } else {
          fail("unexpected import fixture route")
        }
        let report_version = if drift_after_authorize &&
          writes.authorizations > 0 &&
          !drifted &&
          path.has_suffix("&format=versions") {
          drifted = true
          version + 1
        } else {
          version
        }
        headers["Last-Modified-Version"] = report_version.to_string()
        headers["Total-Results"] = rows.length().to_string()
        conn.send_response(200, "Synthetic", extra_headers=headers)
        conn.text.write(doc.stringify())
        conn.end_response()
      })
    })
    run(@sdk.Client::new(base_url=writes.base_url), writes)
  })
}

///|
fn import_source(
  count : Int32,
  first_without_doi~ : Bool = false,
) -> @import.ImportInput raise @import.InputError {
  let parts = Array::makei(count, index => {
    if first_without_doi && index == 0 {
      "{\"itemType\":\"book\",\"title\":\"Item 0\",\"date\":\"2020\",\"creators\":[{\"creatorType\":\"author\",\"lastName\":\"Lee\"}]}"
    } else {
      "{\"itemType\":\"book\",\"title\":\"Item \{index}\",\"DOI\":\"10.42/\{index}\"}"
    }
  })
  let input = "[" + parts.join(",") + "]"
  @import.ImportInput::parse_zotero(@utf8.encode(input))
}

///|
async test "ImportOperation Add stops after one unconfirmed create in a 50-row batch" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
        on_existing=Add,
        tags=["Reading"],
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize("Synthetic import")))
      assert_eq(writes.sizes, [50])
      assert_eq(writes.authorizations, 1)
      assert_true(report.entries[0].write_result is Some(Failed(422)))
      assert_true(report.entries[49].write_result is Some(Created(_, _)))
      assert_true(report.entries[50].write_result is None)
    },
    reject_first_create=true,
  )
}

///|
async test "ImportOperation default and explicit Skip continue after a per-item 422" {
  for explicit in [false, true] {
    with_import_writes(
      (client, writes) => {
        let library = client.group_library(@sdk.GroupId::parse("7"))
        let plan = if explicit {
          @import.plan_import(library, import_source(51), on_existing=Skip)
        } else {
          @import.plan_import(library, import_source(51))
        }
        let report = plan
          .operation()
          .submit(() => Some(client.authorize("Synthetic import")))
        assert_eq(writes.sizes, [50, 1])
        assert_eq(writes.conditions, ["0", "49"])
        assert_true(report.entries[0].write_result is Some(Failed(422)))
        assert_true(report.entries[50].write_result is Some(Created(_, _)))
      },
      reject_first_create=true,
    )
  }
}

///|
async test "ImportOperation Add continues past unchanged created tags outside the update replay subset" {
  with_import_writes((client, writes) => {
    let library = client.group_library(@sdk.GroupId::parse("7"))
    let report = @import.plan_import(
        library,
        import_source(51),
        on_existing=Add,
        tags=["é"],
      )
      .operation()
      .submit(() => Some(client.authorize("Synthetic import")))
    assert_eq(writes.sizes, [50, 1])
    assert_true(
      report.failure is None &&
      report.entries.iter().all(row => row.write_result is Some(Created(_, _))),
    )
  })
}

///|
async test "ImportOperation submits 51 creates as two ordered and separately authorized conditional batches" {
  with_import_writes((client, writes) => {
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      import_source(51),
    )
    let operation = plan.operation()
    let report = operation.submit(() => Some(client.authorize("Fixture import")))
    assert_eq(writes.authorizations, 2)
    assert_eq(writes.sizes, [50, 1])
    assert_eq(writes.conditions, ["0", "50"])
    assert_true(
      report.failure is None &&
      report.entries.iter().all(row => row.write_result is Some(Created(_, _))),
    )
    assert_eq(
      report.entries[50].before_version.map(version => version.0),
      Some(50L),
    )
    let second = Ok(operation.submit(() => fail("replayed operation"))) catch {
      error => Err(error)
    }
    assert_true(second is Err(@import.AlreadySubmitted))
    assert_eq(writes.sizes, [50, 1])
  })
}

///|
async test "ImportOperation preserves confirmed first-batch successes and leaves the next input undispatched after unrelated library change" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize("Fixture import")))
      assert_eq(writes.authorizations, 1)
      assert_eq(writes.sizes, [50])
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(
        report.entries[:50]
        .iter()
        .all(row => row.write_result is Some(Created(_, _))),
      )
      assert_true(report.entries[50].write_result is None)
    },
    outside_write=true,
  )
}

///|
async test "ImportOperation cancellation after second dispatch preserves created and unknown positions without replay" {
  let reached = @async.Semaphore(1, initial_value=0)
  let wait = @async.Semaphore(1, initial_value=0)
  @async.with_timeout(6000, () => {
    with_import_writes(
      (client, writes) => {
        let plan = @import.plan_import(
          client.group_library(@sdk.GroupId::parse("7")),
          import_source(51),
        )
        let operation = plan.operation()
        @async.with_task_group(tasks => {
          let active = tasks.spawn(
            () => {
              operation.submit(() => Some(client.authorize("Fixture import")))
            },
            allow_failure=true,
          )
          reached.acquire()
          active.cancel()
          let canceled = Ok(active.wait()) catch { error => Err(error) }
          assert_true(canceled is Err(_))
          let report = operation.report()
          assert_true(
            report.entries[:50]
            .iter()
            .all(row => row.write_result is Some(Created(_, _))),
          )
          assert_true(
            report.entries[50].write_result is Some(Unknown({ index: 50, .. })),
          )
          let replay = Ok(
            operation.submit(() => fail("canceled operation replay")),
          ) catch {
            error => Err(error)
          }
          assert_true(replay is Err(@import.AlreadySubmitted))
          assert_eq(writes.sizes, [50, 1])
          assert_eq(writes.authorizations, 2)
        })
      },
      after_write=batch => {
        if batch == 2 {
          reached.release()
          wait.acquire()
        }
      },
    )
  })
}

///|
async test "Import authorization can wait for a prompt while an already authorized import submits" {
  let prompting = @async.Semaphore(1, initial_value=0)
  let respond = @async.Semaphore(1, initial_value=0)
  @async.with_timeout(5000, () => {
    with_import_writes(
      (client, writes) => {
        let library = client.group_library(@sdk.GroupId::parse("7"))
        let plan = @import.plan_import(library, import_source(1))
        let ready = client.authorize_import("Already authorized")
        @async.with_task_group(tasks => {
          let waiting = tasks.spawn(() => {
            client.authorize_import("Pending prompt")
          })
          prompting.acquire()
          let imported = plan.operation().submit(() => Some(ready))
          assert_true(
            imported.entries is [{ write_result: Some(Created(_, _)), .. }],
          )
          assert_eq(writes.sizes, [1])
          respond.release()
          ignore(waiting.wait())
        })
      },
      on_authorize=number => {
        if number == 2 {
          prompting.release()
          respond.acquire()
        }
      },
    )
  })
}

///|
async test "Concurrent import plans for the same DOI allow only one conditional dispatch" {
  @async.with_timeout(7000, () => {
    with_import_writes((client, writes) => {
      let library = client.group_library(@sdk.GroupId::parse("7"))
      let source = import_source(1)
      let first = @import.plan_import(library, source).operation()
      let second = @import.plan_import(library, source).operation()
      let ready = @async.Semaphore(2, initial_value=0)
      let start = @async.Semaphore(2, initial_value=0)
      let authorize = async fn() {
        let grant = client.authorize_import("Concurrent fixture")
        ready.release()
        start.acquire()
        Some(grant)
      }
      @async.with_task_group(tasks => {
        let a = tasks.spawn(() => first.submit(authorize))
        let b = tasks.spawn(() => second.submit(authorize))
        ready.acquire()
        ready.acquire()
        start.release()
        start.release()
        let reports = [a.wait(), b.wait()]
        assert_true(
          reports
          .iter()
          .any(result => {
            result.entries is [{ write_result: Some(Created(_, _)), .. }]
          }),
        )
        assert_true(
          reports
          .iter()
          .any(result => {
            result.failure is Some({ reason: VersionConflict, .. }) &&
            result.entries is [{ write_result: None, .. }]
          }),
        )
        assert_eq(writes.sizes, [1])
      })
    })
  })
}

///|
async test "Mutating source and preview JSON does not change the authorized payload or later evidence" {
  with_import_writes((client, writes) => {
    let source = import_source(1)
    let plan = @import.plan_import(
      client.group_library(@sdk.GroupId::parse("7")),
      source,
    )
    let rows = plan.entries()
    guard rows[0].write is Some(Object(preview)) &&
      plan.source_rows() is [Object(input)] else {
      fail("expected independent preview and input rows")
    }
    preview["DOI"] = Json::string("10.42/edited-preview")
    input["DOI"] = Json::string("10.42/edited-source")
    rows.clear()
    let result = plan
      .operation()
      .submit(() => Some(client.authorize_import("Fixture import")))
    assert_true(result.entries is [{ write_result: Some(Created(_, _)), .. }])
    assert_true(plan.source_rows() is [{ "DOI": "10.42/0", .. }])
    assert_true(
      plan.entries() is [{ write: Some({ "DOI": "10.42/0", .. }), .. }],
    )
    assert_eq(writes.sizes, [1])
  })
}

///|
async test "ImportOperation rechecks later DOI candidates even when the first receipt and full table explain the version" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51, first_without_doi=true),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize_import("Fixture import")))
      assert_eq(writes.sizes, [50])
      assert_eq(writes.authorizations, 1)
      assert_true(
        report.entries[:50]
        .iter()
        .all(row => row.write_result is Some(Created(_, _))),
      )
      assert_true(
        report.entries[50].write_result is None &&
        report.failure is Some({ reason: VersionConflict, .. }),
      )
    },
    attach_doi=true,
  )
}

///|
async test "ImportOperation discards schema evidence when the catalog changes during authorization" {
  let mut schema = 44
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(1),
      )
      let report = plan
        .operation()
        .submit(() => {
          let grant = client.authorize_import("Fixture import")
          schema = 45
          Some(grant)
        })
      assert_true(report.failure is Some({ reason: VersionConflict, .. }))
      assert_true(report.entries is [{ write_result: None, .. }])
      assert_true(writes.sizes.is_empty())
    },
    schema_version=() => schema,
  )
}

///|
async test "Later import receipts and recovery never disclose a previous grant as an item key" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
      )
      let operation = plan.operation()
      ignore(
        operation.submit(() => Some(client.authorize_import("Fixture import"))),
      )
      let report = operation.report()
      assert_eq(writes.sizes, [50, 1])
      assert_true(report.entries[50].entry.key is None)
      guard report.entries[50].write_result is Some(Unknown(evidence)) else {
        fail("untrusted key was confirmed")
      }
      assert_true(
        evidence.response_keys.is_empty() && evidence.candidates.is_empty(),
      )
    },
    collide_history=true,
  )
}

///|
async test "A later grant redacts a previously confirmed key but keeps its status" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize_import("Fixture import")))
      assert_eq(writes.sizes, [50])
      assert_true(report.entries[0].write_result is Some(Created(None, _)))
      assert_true(report.entries[0].entry.key is None)
    },
    collide_prior_result=true,
  )
}

///|
async test "Import report publishes the personal account established during the first batch" {
  with_import_writes(
    (client, _) => {
      let plan = @import.plan_import(
        client.personal_library(),
        import_source(51),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize_import("Fixture import")))
      assert_true(
        report.entries[0]
        is {
          personal_user_id: Some(17L),
          write_result: Some(Created(_, _)),
          ..
        },
      )
      assert_true(
        report.entries[50]
        is {
          personal_user_id: Some(17L),
          write_result: Some(Created(_, _)),
          ..
        },
      )
    },
    personal=true,
  )
}

///|
async test "Second import authorization keeps a prior grant out of independent cooldown diagnostics" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize_import("Fixture import")))
      assert_eq(writes.authorizations, 2)
      assert_eq(writes.sizes, [50])
      assert_true(report.entries[0].write_result is Some(Created(_, _)))
      assert_true(report.entries[50].write_result is None)
      assert_true(
        report.failure
        is Some({ http_status: Some(429), retry_after_seconds: None, .. }),
      )
      let independent = @sdk.Client::new(base_url=writes.base_url)
      let result = Ok(independent.server_info()) catch { error => Err(error) }
      assert_true(
        result
        is Err(
          @sdk.ClientError({ reason: HttpError, retry_after_seconds: None, .. }),
        ),
      )
    },
    authorization_cooldown=true,
  )
}

///|
async test "Unbound import authorization keeps discovery 429 private for independent clients" {
  let mut armed = false
  let mut discoveries = 0
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
      )
      let mut prompt_failure = None
      let report = plan
        .operation()
        .submit(() => {
          let prompt_client = if writes.authorizations == 0 {
            client
          } else {
            armed = true
            @sdk.Client::new(base_url=writes.base_url)
          }
          Some(prompt_client.authorize_import("Fixture import")) catch {
            @sdk.ClientError(failure) as error => {
              prompt_failure = Some(failure)
              raise error
            }
            error => raise error
          }
        })
      assert_eq(writes.authorizations, 1)
      assert_eq(writes.sizes, [50])
      assert_true(report.entries[0].write_result is Some(Created(_, _)))
      assert_true(report.entries[50].write_result is None)
      assert_true(
        prompt_failure
        is Some(
          {
            operation: "server_info",
            http_status: Some(429),
            retry_after_seconds: None,
            ..
          },
        ),
      )
      assert_true(
        report.failure
        is Some({ http_status: Some(429), retry_after_seconds: None, .. }),
      )
      let independent = @sdk.Client::new(base_url=writes.base_url)
      let result = Ok(independent.server_info()) catch { error => Err(error) }
      assert_true(
        result
        is Err(
          @sdk.ClientError({ reason: HttpError, retry_after_seconds: None, .. }),
        ),
      )
      assert_eq(discoveries, 1)
    },
    authorization_cooldown=true,
    throttle_discovery=() => {
      if armed {
        discoveries += 1
      }
      armed
    },
  )
}

///|
async test "Successful unbound import authorization caches the discovered instance" {
  let mut discoveries = 0
  with_import_writes(
    (client, writes) => {
      let first = client.authorize_import("Fixture import")
      let second = client.authorize_import("Fixture import")
      assert_eq(first.server_id.0, "batches-fixture")
      assert_eq(second.server_id.0, first.server_id.0)
      assert_eq(writes.authorizations, 2)
      assert_eq(discoveries, 1)
    },
    throttle_discovery=() => {
      discoveries += 1
      false
    },
  )
}

///|
async test "A second import batch hides a 429 delay matching a prior grant" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(51),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize_import("Fixture import")))
      assert_eq(writes.sizes, [50, 1])
      assert_true(
        report.failure
        is Some({ http_status: Some(429), retry_after_seconds: None, .. }),
      )
      assert_true(
        report.entries[50].write_result
        is Some(Rejected({ retry_after_seconds: None, .. })),
      )
      let later = Ok(client.server_info()) catch { error => Err(error) }
      assert_true(
        later is Err(@sdk.ClientError({ retry_after_seconds: None, .. })),
      )
    },
    history_cooldown=true,
  )
}

///|
async test "Import revalidation after authorization rescans once and keeps the planned version" {
  with_import_writes(
    (client, writes) => {
      let plan = @import.plan_import(
        client.group_library(@sdk.GroupId::parse("7")),
        import_source(1),
      )
      let report = plan
        .operation()
        .submit(() => Some(client.authorize_import("Fixture import")))
      assert_true(report.entries is [{ write_result: Some(Created(_, _)), .. }])
      assert_eq(writes.conditions, ["0"])
    },
    drift_after_authorize=true,
  )
}
