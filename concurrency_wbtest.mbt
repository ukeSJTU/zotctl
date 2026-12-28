///|
// Only one saturation scenario can park all four process-wide reads at once.
let saturation : @async.Mutex = @async.Mutex()

///|
priv enum CancelStage {
  Queued
  InFlight
  Backoff
}

///|
async fn isolated_saturation(run : async () -> Unit) -> Unit {
  saturation.acquire()
  defer saturation.release()
  run()
}

///|
async fn saturated(run : async () -> Unit) -> Unit {
  let entered = @async.Semaphore(4, initial_value=0)
  let release = @async.Semaphore(4, initial_value=0)
  let blocker = {
    ..Client::new(),
    send: (_, _) => {
      entered.release()
      release.acquire()
      fixture()
    },
  }
  @async.with_task_group() <| group => {
    for _ in 0..<4 {
      group.spawn_bg(() => ignore(blocker.server_info()))
    }
    for _ in 0..<4 {
      entered.acquire()
    }
    run()
    for _ in 0..<4 {
      release.release()
    }
  }
}

///|
async test "Z001 queued resource does not time out, retry or bypass root reads" {
  isolated_saturation() <| () => {
    let sent = []
    let waits = []
    let client = {
      ..Client::new(timeout_ms=5),
      wait: ms => waits.push(ms),
      send: (req, ms) => {
        if req.url.has_suffix("/api/") {
          return fixture()
        }
        sent.push(ms)
        {
          status: 200,
          headers: { "Last-Modified-Version": "1" },
          body: b"{\"key\":\"ABCD2345\",\"version\":1,\"library\":{\"type\":\"user\",\"id\":1},\"data\":{\"itemType\":\"book\"}}",
        }
      },
    }
    ignore(client.server_info())
    @async.with_timeout(5000, () => {
      @async.with_task_group() <| group => {
        saturated(() => {
          let task = group.spawn(() => {
            client.personal_library().items().get(ItemKey::parse("ABCD2345"))
          })
          @async.sleep(30)
          assert_true(task.try_wait() is None)
          assert_eq(sent, [])
          assert_eq(waits, [])
          group.spawn_bg(() => assert_eq(task.wait().key.0, "ABCD2345"))
        })
      }
    })
    assert_eq(sent, [5])
    assert_eq(waits, [])
  }
}

///|
async test "Z001 retries relinquish their slot then queue again after backoff" {
  isolated_saturation() <| () => {
    for interrupted in [false, true] {
      let waiting = @async.Semaphore(1, initial_value=0)
      let proceed = @async.Semaphore(1, initial_value=0)
      let mut sends = 0
      let client = {
        ..Client::new(),
        send: (_, _) => {
          sends += 1
          if sends == 1 {
            if interrupted {
              fail("disconnect")
            }
            return { status: 503, headers: {}, body: b"", }
          }
          fixture()
        },
        wait: _ => {
          waiting.release()
          proceed.acquire()
        },
      }
      @async.with_timeout(5000, () => {
        @async.with_task_group() <| group => {
          let retry = group.spawn(() => client.server_info())
          waiting.acquire()
          saturated(() => {
            proceed.release()
            @async.pause()
            assert_eq(sends, 1)
          })
          assert_eq(retry.wait().api_version, 3)
        }
      })
      assert_eq(sends, 2)
    }
  }
}

///|
async test "Z001 cancellation during queue, transport and backoff stops dispatch" {
  isolated_saturation() <| () => {
    let stages : Array[CancelStage] = [Queued, InFlight, Backoff]
    for stage in stages {
      let queued = stage is Queued
      let started = @async.Semaphore(1, initial_value=0)
      let mut sends = 0
      let client = {
        ..Client::new(),
        send: (_, _) => {
          sends += 1
          if stage is InFlight {
            started.release()
            @async.sleep(10000)
          }
          { status: 503, headers: {}, body: b"", }
        },
        wait: _ => {
          started.release()
          @async.sleep(10000)
        },
      }
      async fn cancel_read() {
        @async.with_task_group() <| group => {
          let task = group.spawn(() => client.server_info(), allow_failure=true)
          if queued {
            @async.pause()
          } else {
            started.acquire()
          }
          task.cancel()
          try task.wait() catch {
            @async.WaitedTaskAlreadyCancelled => ()
            e => raise e
          } noraise {
            _ => fail("expected cancellation")
          }
        }
      }
      @async.with_timeout(5000, () => {
        if queued {
          saturated(cancel_read)
        } else {
          cancel_read()
        }
        saturated(() => ())
      })
      assert_eq(sends, if queued { 0 } else { 1 })
    }
  }
}

///|
async test "Z008 only the discovery GET queues behind saturated reads" {
  isolated_saturation() <| () => {
    let events = []
    fn client(id : String) -> Client raise {
      {
        ..Client::new(),
        send: (_, _) => {
          events.push("GET " + id)
          prompt_root(id)
        },
        send_auth: (_, _, _) => {
          events.push("POST " + id)
          {
            status: 200,
            headers: { "Zotero-Server-ID": id },
            body: b"{\"key\":\"SyntheticOnly\",\"remember\":true}",
          }
        },
      }
    }
    let bound = client("bound")
    let fresh = client("fresh")
    ignore(bound.server_info())
    @async.with_timeout(5000, () => {
      @async.with_task_group() <| group => {
        saturated(() => {
          group.spawn_bg(() => ignore(fresh.authorize("Example")))
          @async.pause()
          assert_true(bound.authorize("Example").remember)
          assert_eq(events, ["GET bound", "POST bound"])
        })
      }
    })
    assert_eq(events, ["GET bound", "POST bound", "GET fresh", "POST fresh"])
  }
}

///|
async test "Z001 exhausted transport timeouts release all read slots" {
  isolated_saturation() <| () => {
    let client = {
      ..Client::new(),
      send: (_, _) => {
        @async.with_timeout(1, () => @async.sleep(1000))
        fixture()
      },
      wait: _ => (),
    }
    @async.with_timeout(5000, () => {
      assert_true(failure(client).reason is Timeout)
      saturated(() => ())
    })
  }
}
