///|
const CSL_MEDIA_TYPE = "application/vnd.citationstyles.csl+json"

///|
priv struct Target {
  source : Source
  path : String
}

///|
fn doi_path(doi : String) -> String {
  guard doi.split_once("/") is Some((prefix, suffix)) else {
    abort("normalized DOI required")
  }
  let encoded = suffix
    .split("/")
    .map(segment => {
      match segment {
        "." => "%2E"
        ".." => "%2E%2E"
        _ => @percent.encode(segment)
      }
    })
    .collect()
    .join("%2F")
  "/\{prefix}/\{encoded}"
}

///|
async fn open_https(uri : String) -> @http.ClientConnection {
  @http.ClientConnection(uri, trust=SystemRoot)
}

///|
async fn Resolver::request(
  self : Resolver,
  target : Target,
  status : Ref[Int32?],
) -> (@http.ResponseHeader, Bytes?) {
  let conn = (self.open)("https://\{target.source.host()}")
  defer conn.close()
  conn.request(Get, target.path, extra_headers={ "Accept": CSL_MEDIA_TYPE })
  let header = conn.end_request()
  status.val = Some(header.code)
  (
    header,
    if header.code == 200 && is_csl_media(header.headers) {
      read_csl_body(conn)
    } else {
      Some(b"")
    },
  )
}

///|
const CSL_BODY_LIMIT = 4_194_304

///|
async fn read_csl_body(conn : @http.ClientConnection) -> Bytes? {
  let body = @buffer.Buffer()
  let chunk = FixedArray::make(8192, b'\x00')
  while true {
    // The Native connection delivers already decompressed bytes. Probe at
    // most one byte beyond the limit and let the caller close immediately.
    let size = chunk.length().min(CSL_BODY_LIMIT + 1 - body.length())
    let n = conn.read_into(chunk.mut_view(end=size))
    if n == 0 {
      break
    }
    if n > CSL_BODY_LIMIT - body.length() {
      return None
    }
    body.write_iter(chunk[:n].iter())
  }
  Some(body.to_bytes())
}

///|
priv struct AttemptError {
  reason : FailureReason
  retryable : Bool
  status : Int32?
}

///|
async fn Resolver::request_in_slot(
  self : Resolver,
  target : Target,
) -> Attempt? {
  self.slots.acquire()
  defer self.slots.release()
  if @async.is_being_cancelled() {
    @async.pause()
  }
  guard self.remaining_ms(target.source) == 0N else { return None }
  let status = Ref(None)
  let attempt = Ok(
    @async.with_timeout(self.timeout_ms, () => self.request(target, status)),
  ) catch {
    e if @async.is_being_cancelled() => raise e
    @async.TimeoutError =>
      Err({ reason: Timeout, retryable: true, status: status.val, })
    e => {
      let retryable = connection_interrupted(e)
      let reason = if !retryable &&
        (
          status.val is Some(_) ||
          e is @http.ProtocolError::_ ||
          e is @utf8.Malformed::_
        ) {
        InvalidHttpResponse
      } else {
        Transport
      }
      Err({ reason, retryable, status: status.val, })
    }
  }
  Some(attempt)
}

///|
fn connection_interrupted(err : Error) -> Bool {
  match err {
    @io.UnexpectedEof | @os_error.OsError(_, ..) => true
    @io.ReaderError::TransportError(inner, ..)
    | @io.WriterError::TransportError(inner, ..) =>
      connection_interrupted(inner)
    _ => false
  }
}
