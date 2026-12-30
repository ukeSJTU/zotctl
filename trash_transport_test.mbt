///|
async test "Items::list_trash shares the standard read cooldown" {
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      check_item_request(req, None)
      conn.send_response(503, "Fixture busy", extra_headers={
        "Zotero-Server-ID": "groups-fixture",
        "Retry-After": "90",
      })
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      let first = expect_failure(() => ignore(items.list_trash()))
      assert_true(first.reason is HttpError)
      assert_eq(first.http_status, Some(503))
      assert_eq(first.retry_after_seconds, Some(90N))
      let second = expect_failure(() => ignore(items.list_trash()))
      assert_true(second.reason is HttpError)
      assert_true(second.retry_after_seconds is Some(n) && n > 30N && n <= 90N)
      assert_eq(requests.length(), 2)
    },
  )
}

///|
async test "Items::list_trash propagates external cancellation without retrying" {
  let partial = @async.Semaphore(1, initial_value=0)
  @async.with_timeout(5000, () => {
    with_groups(
      (req, conn) => {
        assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
        conn.send_response(200, "Fixture", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Last-Modified-Version": "10",
          "Total-Results": "1",
        })
        conn.text.write("[")
        partial.release()
        @async.sleep(10000)
      },
      (client, requests) => {
        let items = client.group_library(@zotctl.GroupId::parse("7")).items()
        @async.with_task_group(tasks => {
          let task = tasks.spawn(allow_failure=true, () => items.list_trash())
          partial.acquire()
          task.cancel()
          try task.wait() catch {
            @async.WaitedTaskAlreadyCancelled => ()
            error => raise error
          } noraise {
            _ => fail("cancelled trash read unexpectedly returned")
          }
        })
        assert_eq(requests.map(r => r.path), ["/api/", GROUP_TRASH + TRASH_SCAN])
      },
    )
  })
}

///|
async test "Items::list_trash retries a transient HTTP failure on the same read route" {
  let mut attempts = 0
  with_groups(
    (req, conn) => {
      assert_eq(req.path, GROUP_TRASH + TRASH_SCAN)
      check_item_request(req, None)
      attempts += 1
      if attempts == 1 {
        conn.send_response(503, "Temporary fixture error", extra_headers={
          "Zotero-Server-ID": "groups-fixture",
          "Retry-After": "0",
        })
      } else {
        send_trash_fixture(conn, [])
      }
    },
    (client, requests) => {
      let items = client.group_library(@zotctl.GroupId::parse("7")).items()
      assert_true(items.list_trash().entries.is_empty())
      assert_eq(requests.map(r => r.path), [
        "/api/",
        GROUP_TRASH + TRASH_SCAN,
        GROUP_TRASH + TRASH_SCAN,
      ])
    },
  )
}
