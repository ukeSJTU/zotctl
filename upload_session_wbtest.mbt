///|
async test "upload expires at one hour before a continuation can call authorization" {
  let now = Ref(1000L)
  let sent = []
  let client = upload_clock_client(now, sent)
  let session = upload_clock_session(client)
  let first = client.authorize("Fixture")
  let interrupted = session.run(() => first)
  assert_true(interrupted.phase is Staged)
  assert_true(interrupted.can_resume)
  assert_eq(sent, ["apply", "transfer"])
  now.val += 3_600_000L
  let mut calls = 0
  let result = session.continue_registration(() => {
    calls += 1
    client.authorize("Fixture")
  })
  assert_true(result.phase is Staged)
  assert_true(result.status is Stopped({ reason: Timeout, .. }))
  assert_false(result.can_resume)
  assert_eq(calls, 0)
  assert_eq(sent, ["apply", "transfer"])
}

///|
async test "upload does not dispatch after a shielded callback returns to a cancelled session" {
  let now = Ref(1000L)
  let sent = []
  let client = upload_clock_client(now, sent)
  let session = upload_clock_session(client)
  let grant = client.authorize("Fixture")
  let entered = @async.Semaphore(1, initial_value=0)
  @async.with_task_group(group => {
    let task = group.spawn(() => {
      session.run(() => {
        @async.protect_from_cancel(() => {
          entered.release()
          @async.pause()
          grant
        })
      })
    })
    entered.acquire()
    task.cancel()
    let cancelled = Ok(task.wait()) catch { e => Err(e) }
    assert_true(cancelled is Err(@async.WaitedTaskAlreadyCancelled))
  })
  assert_eq(sent, [])
  assert_true(
    session.outcome() is Some({ phase: Prepared, status: Stopped(_), .. }),
  )
}

///|
async test "upload rechecks expiry after opening the fixed receiver connection" {
  let now = Ref(1000L)
  let sent = []
  let base = upload_clock_client(now, sent)
  let client = {
    ..base,
    open_creation: (authority, req) => {
      let connection = (base.open_creation)(authority, req)
      if req.url.contains("/uploads/") {
        now.val += 3_600_000L
      }
      connection
    },
  }
  let session = upload_clock_session(client)
  let outcome = session.run(() => client.authorize("Fixture"))
  assert_true(outcome.phase is ApplicationConfirmed)
  assert_true(outcome.status is Stopped({ reason: Timeout, .. }))
  assert_false(outcome.can_resume)
  assert_eq(sent, ["apply"])
}

///|
async test "upload honors preflight cooldown without holding the shared write gate" {
  let now = Ref(1000L)
  let sent = []
  let id = "upload-cooldown-fixture"
  let base = upload_clock_client(now, sent, id~)
  let mut throttled = false
  let waited_under_gate = []
  let client = {
    ..base,
    send: (request, timeout) => {
      if sent == ["apply"] &&
        request.url.has_suffix("/items/ABCD2345") &&
        !throttled {
        throttled = true
        { status: 429, headers: { "Retry-After": "1" }, body: b"", }
      } else {
        (base.send)(request, timeout)
      }
    },
    wait: ms => {
      let locked = match submissions.get(id) {
        Some(gate) if gate.lock.try_acquire() => {
          gate.lock.release()
          false
        }
        Some(_) => true
        None => false
      }
      waited_under_gate.push((ms, locked))
      now.val += ms.to_int64()
    },
  }
  let session = upload_clock_session(client)
  assert_true(
    session.run(() => client.authorize("Fixture")).status is Registered(_),
  )
  assert_eq(waited_under_gate, [(1000, false)])
  assert_eq(sent, ["apply", "transfer", "registration"])
}

///|
async test "upload uses the actual default-port Host rather than its normalized service identity" {
  let sent = []
  let base = upload_clock_client(Ref(1000L), sent)
  let authority = Client::new(base_url="http://localhost/api/")
  let hosts = []
  let client = {
    ..base,
    url: authority.url,
    service: authority.service,
    open_creation: (host, req) => {
      hosts.push(host)
      assert_true(req.url.has_prefix("http://127.0.0.1/api/"))
      (base.open_creation)(host, req)
    },
  }
  let session = upload_clock_session(client)
  assert_true(
    session.run(() => client.authorize("Fixture")).status is Registered(_),
  )
  assert_eq(hosts, ["127.0.0.1", "127.0.0.1", "127.0.0.1"])
  assert_eq(sent, ["apply", "transfer", "registration"])
}

///|
async test "uploads queued behind the same writer do not circulate through the write gate" {
  let id = "upload-contended-fixture"
  let sent_a = []
  let sent_b = []
  let a = upload_clock_client(Ref(1000L), sent_a, id~)
  let b = upload_clock_client(Ref(1000L), sent_b, id~)
  let session_a = upload_clock_session(a)
  let session_b = upload_clock_session(b)
  let first_a = a.authorize("Fixture")
  let first_b = b.authorize("Fixture")
  let entered = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  @async.with_timeout(1000, () => {
    @async.with_task_group(group => {
      group.spawn_bg(() => {
        serialize_submission(ServerId(id), () => {
          entered.release()
          release.acquire()
        })
      })
      entered.acquire()
      let start = (
        session : UploadSession,
        client : Client,
        first : Authorization,
      ) => {
        let mut calls = 0
        session.run(() => {
          calls += 1
          if calls == 1 {
            first
          } else {
            client.authorize("Fixture")
          }
        })
      }
      let first = group.spawn(() => start(session_a, a, first_a))
      let second = group.spawn(() => start(session_b, b, first_b))
      @async.pause()
      release.release()
      assert_true(first.wait().status is Registered(_))
      assert_true(second.wait().status is Registered(_))
    })
  })
  assert_eq(sent_a, ["apply", "transfer", "registration"])
  assert_eq(sent_b, ["apply", "transfer", "registration"])
}

///|
async test "upload repeats a preflight that overlaps another same-instance write" {
  let id = "upload-preflight-revision-fixture"
  let sent = []
  let base = upload_clock_client(Ref(1000L), sent, id~)
  let observed = @async.Semaphore(1, initial_value=0)
  let replaced = @async.Semaphore(1, initial_value=0)
  let mut reads = 0
  let client = {
    ..base,
    send: (req, timeout) => {
      let reply = (base.send)(req, timeout)
      if !req.url.has_suffix("/items/ABCD2345") {
        return reply
      }
      reads += 1
      if reads == 2 {
        observed.release()
        replaced.acquire()
      } else if reads == 3 {
        let body = @utf8.decode(reply.body).replace(
          old="imported_file",
          new="linked_file",
        )
        return { ..reply, body: @utf8.encode(body), }
      }
      reply
    },
  }
  let session = upload_clock_session(client)
  @async.with_timeout(1000, () => {
    @async.with_task_group(group => {
      let task = group.spawn(() => {
        session.run(() => client.authorize("Fixture"))
      })
      observed.acquire()
      serialize_submission(ServerId(id), () => {
        mark_submission_dispatched(ServerId(id))
      })
      replaced.release()
      assert_true(task.wait().status is Stopped({ reason: InputError, .. }))
    })
  })
  assert_eq(reads, 3)
  assert_eq(sent, [])
}

///|
async test "note creation can dispatch while upload is preflighting the same instance" {
  let id = "mixed-upload-note-fixture"
  let sent = []
  let base = upload_clock_client(Ref(1000L), sent, id~)
  let observed = @async.Semaphore(1, initial_value=0)
  let release = @async.Semaphore(1, initial_value=0)
  let mut details = 0
  let client = {
    ..base,
    send: (req, timeout) => {
      if req.url.has_suffix("/items/ABCD2345") {
        details += 1
        if details == 2 {
          observed.release()
          release.acquire()
        }
      }
      (base.send)(req, timeout)
    },
  }
  let session = upload_clock_session(client)
  let stages = []
  let writer = create_fixture(id, stage => {
    stages.push(stage)
    if stage == "root" {
      @async.pause()
    }
  })
  let grant = writer.authorize("Fixture")
  @async.with_timeout(1000, () => {
    @async.with_task_group(group => {
      let task = group.spawn(() => {
        session.run(() => client.authorize("Fixture"))
      })
      observed.acquire()
      ignore(one_note(writer).submit(grant))
      assert_eq(stages.filter(s => s == "headers"), ["headers"])
      release.release()
      assert_true(task.wait().status is Registered(_))
    })
  })
  assert_eq(sent, ["apply", "transfer", "registration"])
}

///|
async test "upload expiry resists wall clock rollback that stays beyond the dispatch time" {
  let wall = Ref(1000L)
  let elapsed_us = Ref(0.0)
  let sent = []
  let base = upload_clock_client(wall, sent, id="upload-wall-rollback-fixture")
  let client = {
    ..base,
    start_elapsed_us: () => {
      let start = elapsed_us.val
      () => elapsed_us.val - start
    },
  }
  let session = upload_clock_session(client)
  let first = client.authorize("Fixture")
  assert_true(session.run(() => first).can_resume)
  wall.val += 3_540_000L
  elapsed_us.val += 3_540_000_000.0
  let still_valid = session.continue_registration(() => first)
  assert_true(still_valid.can_resume)
  wall.val -= 480_000L
  elapsed_us.val += 120_000_000.0
  let mut callbacks = 0
  let expired = session.continue_registration(() => {
    callbacks += 1
    client.authorize("Fixture")
  })
  assert_true(expired.status is Stopped({ reason: Timeout, .. }))
  assert_false(expired.can_resume)
  assert_eq(callbacks, 0)
  assert_eq(sent, ["apply", "transfer"])
}

///|
async fn upload_clock_session(client : Client) -> UploadSession {
  client
  .personal_library()
  .attachments()
  .upload(ItemKey::parse("ABCD2345"), b"abc", "clock.bin", 0L, New)
}

///|
fn upload_clock_client(
  now : Ref[Int64],
  sent : Array[String],
  id~ : String = "upload-clock-fixture",
) -> Client raise {
  let key = "TmpFixtureKey0123456789abcdefXYZ"
  {
    ..Client::new(),
    now_ms: () => now.val,
    cooldowns: Map([]),
    wait: ms => now.val += ms.to_int64(),
    send: (request, _) => {
      if request.url.has_suffix("/items/ABCD2345") {
        {
          status: 200,
          headers: { "Zotero-Server-ID": id, "Last-Modified-Version": "23" },
          body: b"{\"key\":\"ABCD2345\",\"version\":23,\"library\":{\"type\":\"user\",\"id\":0},\"data\":{\"key\":\"ABCD2345\",\"version\":23,\"itemType\":\"attachment\",\"linkMode\":\"imported_file\"}}",
        }
      } else {
        {
          status: 200,
          headers: {
            "X-Zotero-Version": "10.0.11",
            "Zotero-API-Version": "3",
            "Zotero-Schema-Version": "44",
            "Zotero-Server-ID": id,
          },
          body: b"",
        }
      }
    },
    send_auth: (_, _, _) => {
      status: 200,
      headers: { "Zotero-Server-ID": id },
      body: b"{\"key\":\"ClockFixtureGrant\",\"remember\":false}",
    },
    open_creation: (authority, request) => {
      let phase = if request.url.has_suffix("/uploads/" + key) {
        "transfer"
      } else if sent.contains("apply") {
        "registration"
      } else {
        "apply"
      }
      {
        start: () => sent.push(phase),
        write: _ => (),
        response: () => {
          let headers : @http.Headers = {
            "Zotero-Server-ID": id,
            "Last-Modified-Version": "24",
          }
          {
            status: match phase {
              "apply" => 200
              "transfer" => 201
              _ => 204
            },
            headers,
            body: b"",
          }
        },
        read: () => {
          let doc : Json = {
            "url": "http://\{authority}/api/local/uploads/\{key}",
            "uploadKey": key,
            "contentType": "application/octet-stream",
            "prefix": "",
            "suffix": "",
          }
          @utf8.encode(doc.stringify())
        },
        close: () => (),
      }
    },
  }
}
