///|
async test "Z001 four reads across addresses hold slots through the response body" {
  let entered = @async.Semaphore(5, initial_value=0)
  let release = @async.Semaphore(5, initial_value=0)
  let mut arrivals = 0
  @async.with_timeout(5000, () => {
    @async.with_task_group() <| group => {
      let servers = [
        @http.Server(@socket.Addr::parse("127.0.0.1:0")),
        @http.Server(@socket.Addr::parse("127.0.0.1:0")),
      ]
      for server in servers {
        group.spawn_bg(no_wait=true) <| () => {
          server.run_forever() <| ((_, conn) => {
            conn.send_response(200, "OK", extra_headers={
              "Zotero-Server-ID": "limit",
              "Zotero-API-Version": "3",
              "Zotero-Schema-Version": "44",
              "X-Zotero-Version": "10.0.11",
            })
            conn.write(b"a")
            conn.flush_partial_data()
            arrivals += 1
            entered.release()
            release.acquire()
            conn.end_response()
          })
        }
      }
      for i in 0..<5 {
        let client = @zotctl.Client::new(
          base_url="http://\{servers[i%2].local_addr()}/api/",
        )
        group.spawn_bg(() => assert_eq(client.server_info().api_version, 3))
      }
      for _ in 0..<4 {
        entered.acquire()
      }
      @async.sleep(25)
      assert_eq(arrivals, 4)
      release.release()
      entered.acquire()
      assert_eq(arrivals, 5)
      for _ in 0..<4 {
        release.release()
      }
    }
  })
}
