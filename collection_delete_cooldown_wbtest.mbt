///|
priv enum CollectionDeleteThrottleStage {
  BeforeRevalidation
  BeforeDeleteDispatch
  DuringRevalidation
  AtDelete
  DuringRecovery
}

///|
async fn check_shared_collection_delete_cooldown(
  stage : CollectionDeleteThrottleStage,
) -> Unit {
  let grant_key = "90735281"
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let base_url = "http://\{server.local_addr()}/api/"
  let post_grant = Ref(false)
  let post_grant_details = Ref(0)
  let dispatched = Ref(false)
  let now = Ref(2_000_000_000_000L)
  let requests : Array[@http.RequestMethod] = []
  let peer = { ..Client::new(base_url~), now_ms: () => now.val, }
  let published = Ref(None)
  fn publish_existing_cooldown() -> Unit raise {
    let response : Reply = {
      status: 429,
      headers: { "Retry-After": "90735282" },
      body: b"",
    }
    assert_eq(peer.record_cooldown(response), Some(90735282N))
    published.val = Some((requests.length(), deadlines[peer.service]))
    now.val += 1000L
  }
  let row =
    #|{"key":"AAAA2345","version":8,"library":{"type":"group","id":7},"data":{"name":"Root","parentCollection":false}}
  @async.with_task_group(tasks => {
    tasks.spawn_bg(no_wait=true, () => {
      server.run_forever((req, conn) => {
        requests.push(req.meth)
        let headers : @http.Headers = {
          "Zotero-Server-ID": "delete-cooldown-\{server.local_addr()}",
        }
        let (status, body) = match (req.meth, req.path) {
          (Get, "/api/") => {
            headers["X-Zotero-Version"] = "10.0.11"
            headers["Zotero-API-Version"] = "3"
            headers["Zotero-Schema-Version"] = "44"
            (200, "")
          }
          (Get, "/api/groups/7/collections?start=0&limit=100") if post_grant.val &&
            stage is DuringRevalidation => {
            headers["Retry-After"] = grant_key
            (429, "")
          }
          (Get, "/api/groups/7/collections?start=0&limit=100") => {
            headers["Last-Modified-Version"] = "10"
            headers["Total-Results"] = "1"
            (200, "[\{row}]")
          }
          (Get, "/api/groups/7/collections/AAAA2345") if dispatched.val &&
            stage is DuringRecovery => {
            headers["Retry-After"] = grant_key
            (429, "")
          }
          (Get, "/api/groups/7/collections/AAAA2345") => {
            if post_grant.val && stage is BeforeDeleteDispatch {
              post_grant_details.val += 1
              // The second detail GET closes the post-authorization proof.
              if post_grant_details.val == 2 {
                publish_existing_cooldown()
              }
            }
            headers["Last-Modified-Version"] = "8"
            (200, row)
          }
          (
            Get,
            "/api/groups/7/collections/AAAA2345/items?start=0&limit=100&includeTrashed=1",
          ) => {
            headers["Last-Modified-Version"] = "10"
            headers["Total-Results"] = "0"
            (200, "[]")
          }
          (Post, "/api/local/authorize") => {
            ignore(conn.read_all())
            post_grant.val = true
            (200, "{\"key\":\"\{grant_key}\",\"remember\":false}")
          }
          (Delete, "/api/groups/7/collections/AAAA2345") if stage is AtDelete => {
            headers["Retry-After"] = grant_key
            (429, "")
          }
          (Delete, "/api/groups/7/collections/AAAA2345") if stage
            is DuringRecovery => {
            dispatched.val = true
            (200, "")
          }
          _ => fail("unexpected fixture request: \{req.path}")
        }
        conn.send_response(status, "Fixture", extra_headers=headers)
        if !body.is_empty() {
          conn.text.write(body)
        }
      })
    })
    let client = { ..Client::new(base_url~), now_ms: () => now.val, }
    defer {
      deadlines.remove(client.service)
      private_cooldown_deadlines.remove(client.service)
    }
    let op = client
      .group_library(GroupId::parse("7"))
      .collections()
      .delete(Name("Root"))
      .operation()
    try
      op.submit(accept=AcceptPermanentCascade, authorize=() => {
        let grant = client.authorize("Fixture")
        if stage is BeforeRevalidation {
          publish_existing_cooldown()
        }
        grant
      })
    catch {
      ClientError(f) => {
        assert_true(
          stage
          is (BeforeRevalidation | BeforeDeleteDispatch | DuringRevalidation),
        )
        assert_eq(
          f.http_status,
          if stage is DuringRevalidation {
            Some(429)
          } else {
            None
          },
        )
        assert_eq(f.retry_after_seconds, None)
      }
      e => raise e
    } noraise {
      { outcome: CollectionDeleteRejected(f), .. } => {
        assert_true(stage is AtDelete)
        assert_eq(f.http_status, Some(429))
        assert_eq(f.retry_after_seconds, None)
      }
      { outcome: Unknown(_), .. } => assert_true(stage is DuringRecovery)
      _ => fail("expected throttle")
    }
    assert_eq(
      requests.iter().filter(meth => meth is Delete).count(),
      if stage
        is (BeforeRevalidation | BeforeDeleteDispatch | DuringRevalidation) {
        0
      } else {
        1
      },
    )
    let sent = requests.length()
    if stage is (BeforeRevalidation | BeforeDeleteDispatch) {
      guard published.val is Some((at_publication, deadline)) else {
        fail("the peer did not establish the existing cooldown")
      }
      assert_eq(sent, at_publication)
      assert_eq(deadlines[client.service], deadline)
    }
    let new_client = { ..Client::new(base_url~), now_ms: () => now.val, }
    for next in [client, new_client] {
      let f = failure(next)
      assert_true(f.reason is HttpError)
      assert_eq(f.retry_after_seconds, None)
      assert_eq(requests.length(), sent)
    }
  })
}

///|
async test "CollectionDeleteOperation existing cooldown is hidden before dispatching revalidation" {
  check_shared_collection_delete_cooldown(BeforeRevalidation)
}

///|
async test "CollectionDeleteOperation existing cooldown is hidden before dispatching DELETE" {
  check_shared_collection_delete_cooldown(BeforeDeleteDispatch)
}

///|
async test "CollectionDeleteOperation revalidation collision hides the shared delay from both clients" {
  check_shared_collection_delete_cooldown(DuringRevalidation)
}

///|
async test "CollectionDeleteOperation DELETE collision hides the shared delay from both clients" {
  check_shared_collection_delete_cooldown(AtDelete)
}

///|
async test "CollectionDeleteOperation recovery collision cannot publish a shared secret delay" {
  check_shared_collection_delete_cooldown(DuringRecovery)
}

///|
async test "Shared cooldown keeps a colliding delay private for the whole overlapping cooldown" {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:0"))
  let now = Ref(2_000_000_000_000L)
  let sent = Ref(0)
  let client = {
    ..Client::new(base_url="http://\{server.local_addr()}/api/"),
    now_ms: () => now.val,
    send: (_, _) => {
      sent.val += 1
      { status: 429, headers: { "Retry-After": "31" }, body: b"", }
    },
  }
  defer {
    deadlines.remove(client.service)
    private_cooldown_deadlines.remove(client.service)
  }
  let longer : Reply = {
    status: 429,
    headers: { "Retry-After": "154" },
    body: b"",
  }
  let colliding : Reply = {
    status: 429,
    headers: { "Retry-After": "77" },
    body: b"",
  }
  assert_eq(client.record_cooldown(longer), Some(154N))
  assert_eq(
    client.record_cooldown(colliding, hide_delay=delay => delay == 77N),
    None,
  )
  now.val += 77001L
  assert_eq(failure(client).retry_after_seconds, None)
  assert_eq(sent.val, 0)
  now.val += 77000L
  assert_eq(failure(client).retry_after_seconds, Some(31N))
  assert_eq(sent.val, 1)
}
