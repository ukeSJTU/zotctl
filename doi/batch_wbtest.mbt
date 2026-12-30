///|
async test "Resolver batches share normalized work in input order with independent metadata" {
  let paths : Array[String] = []
  with_doi_server(
    (request, conn) => {
      paths.push(request.path)
      if request.path == "/10.42/failed" {
        conn.send_response(404, "Not Found")
        conn.end_response()
      } else {
        serve_csl(
          conn, "{\"type\":\"book\",\"title\":\"shared\",\"custom\":{\"a\":[1]}}",
        )
      }
    },
    (resolver, _) => {
      let inputs = [
        "DOI:10.42/ExAmPlE", "bad", "10.42/failed", "https://doi.org/10.42/example",
        "10.42/FAILED",
      ]
      let batch = resolver.resolve_many(inputs)
      assert_eq(batch.map(entry => entry.input_index), [0, 1, 2, 3, 4])
      assert_eq(batch.map(entry => entry.duplicate_of), [
        None,
        None,
        None,
        Some(0),
        Some(2),
      ])
      assert_eq(batch.map(entry => entry.normalized_doi), [
        Some("10.42/example"),
        None,
        Some("10.42/failed"),
        Some("10.42/example"),
        Some("10.42/failed"),
      ])
      assert_true(batch[1].outcome is Failed({ reason: InvalidInput, .. }))
      assert_true(
        batch[2].outcome
        is Failed({ reason: HttpStatus, http_status: Some(404), .. }),
      )
      assert_true(
        batch[4].outcome
        is Failed({ reason: HttpStatus, http_status: Some(404), .. }),
      )
      guard batch[0].outcome
        is Resolved({ csl: { "custom": { "a": Array(list), .. }, .. }, .. }) else {
        fail("missing first CSL")
      }
      list.push(Json::null())
      assert_true(
        batch[3].outcome
        is Resolved({ csl: { "custom": { "a": Array(other), .. }, .. }, .. }) &&
        other.length() == 1,
      )
      assert_eq(paths.length(), 2)
      let again = resolver.resolve_many(["10.42/example"])
      assert_true(again[0].outcome is Resolved(_))
      assert_eq(paths.length(), 3)
    },
  )
}

///|
async test "Resolver snapshots batch inputs before the first request" {
  let inputs = ["10.42/first", "10.42/snapshot"]
  let paths : Array[String] = []
  with_doi_server(
    (request, conn) => {
      paths.push(request.path)
      inputs[1] = "10.42/replaced"
      serve_csl(conn, "{\"type\":\"book\",\"title\":\"snapshot\"}")
    },
    (resolver, _) => {
      let result = resolver.resolve_many(inputs)
      assert_eq(result[1].normalized_doi, Some("10.42/snapshot"))
      assert_true(paths.contains("/10.42/snapshot"))
      assert_false(paths.contains("/10.42/replaced"))
    },
  )
}

///|
async test "Resolver shares two active HTTP slots across parallel batches and single calls" {
  let entered = @async.Semaphore(4, initial_value=0)
  let release = @async.Semaphore(4, initial_value=0)
  let active = Ref(0)
  let peak = Ref(0)
  with_doi_server(
    (_, conn) => {
      active.val += 1
      defer {
        active.val -= 1
      }
      peak.val = peak.val.max(active.val)
      entered.release()
      release.acquire()
      serve_csl(conn, "{\"type\":\"book\",\"title\":\"bounded\"}")
    },
    (resolver, _) => {
      @async.with_timeout(800, () => {
        @async.with_task_group(group => {
          let batch = group.spawn(() => {
            resolver.resolve_many(["10.42/a", "10.42/b"])
          })
          entered.acquire()
          entered.acquire()
          let other = group.spawn(() => resolver.resolve_many(["10.42/c"]))
          let single = group.spawn(() => resolver.resolve("10.42/d"))
          assert_true(
            @async.with_timeout_opt(25, () => entered.acquire()) is None,
          )
          for _ in 0..<4 {
            release.release()
          }
          assert_true(
            batch.wait().iter().all(result => result.outcome is Resolved(_)),
          )
          assert_true(other.wait()[0].outcome is Resolved(_))
          assert_true(single.wait().outcome is Resolved(_))
        })
      })
    },
  )
  assert_eq(peak.val, 2)
}

///|
async test "Resolver external batch cancellation closes active connections and stops queued work" {
  let entered = @async.Semaphore(4, initial_value=0)
  let closed = @async.Semaphore(4, initial_value=0)
  with_wire_doi_server(
    conn => {
      entered.release()
      assert_true(conn.read() is None)
      closed.release()
    },
    (resolver, services) => {
      @async.with_timeout(1000, () => {
        @async.with_task_group(group => {
          let batch = group.spawn(() => {
            @async.handle_cancellation(() => {
              resolver.resolve_many(["10.42/a", "10.42/b", "10.42/c", "10.42/a"])
            })
          })
          entered.acquire()
          entered.acquire()
          batch.cancel()
          assert_true(batch.wait() is None)
          closed.acquire()
          closed.acquire()
          assert_eq(services.length(), 2)
          let recovery = group.spawn(() => {
            @async.handle_cancellation(() => resolver.resolve("10.42/recovered"))
          })
          entered.acquire()
          assert_eq(services.length(), 3)
          recovery.cancel()
          assert_true(recovery.wait() is None)
          closed.acquire()
        })
      })
    },
  )
}

///|
fn deep_csl_leaf(value : Json, depth : Int32) -> Array[Json] raise {
  let mut child = value
  for _ in 0..<depth {
    match child {
      Array([next]) | { "nested": next, .. } => child = next
      _ => fail("missing nested metadata")
    }
  }
  guard child is Array(leaf) else { fail("missing mutable leaf") }
  leaf
}

///|
async test "Resolver copies deep duplicate CSL metadata without recursion or aliasing" {
  let levels = 120
  let body = "{\"type\":\"book\",\"title\":\"deep\",\"custom\":" +
    "{\"nested\":[".repeat(levels / 2) +
    "[\"original\"]" +
    "]}".repeat(levels / 2) +
    "}"
  with_doi_server((_, conn) => serve_csl(conn, body), (resolver, services) => {
    let single = resolver.resolve("10.42/deep")
    guard single.outcome is Resolved({ csl: { "custom": single, .. }, .. }) else {
      fail("single resolution discarded deep metadata")
    }
    let batch = resolver.resolve_many(["10.42/deep", "DOI:10.42/DEEP"])
    guard batch[0].outcome is Resolved({ csl: { "custom": first, .. }, .. }) &&
      batch[1].outcome is Resolved({ csl: { "custom": second, .. }, .. }) else {
      fail("batch resolution discarded deep metadata")
    }
    assert_eq(services.length(), 2)
    assert_eq(batch[1].duplicate_of, Some(0))
    deep_csl_leaf(first, levels).push(Json::null())
    assert_eq(deep_csl_leaf(first, levels).length(), 2)
    assert_true(deep_csl_leaf(second, levels) is [String("original")])
    assert_true(deep_csl_leaf(single, levels) is [String("original")])
  })

  // Exercise the copy itself independently of the installed parser's depth
  // limit, by giving it an already materialized tree much deeper than that limit.
  let stress_depth = 220000
  let mut tree : Json = ["original"]
  for _ in 0..<stress_depth {
    tree = Json::array([tree])
  }
  let copy = copy_json(tree)
  deep_csl_leaf(copy, stress_depth).push(Json::null())
  assert_eq(deep_csl_leaf(copy, stress_depth).length(), 2)
  assert_true(deep_csl_leaf(tree, stress_depth) is [String("original")])
}
