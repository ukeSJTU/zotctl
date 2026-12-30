///|
/// An invalid resolver configuration.
///
/// ```mbt check
/// test {
///   let result = Ok(@doi.Resolver::new(timeout_ms=0)) catch { e => Err(e) }
///   assert_true(result is Err(@doi.InvalidTimeout))
/// }
/// ```
pub suberror ConfigurationError {
  InvalidTimeout
}

///|
/// Independent CSL resolver; creating it does not open a connection.
///
/// ```mbt check
/// test {
///   let _ : @doi.Resolver = @doi.Resolver::new()
/// }
/// ```
struct Resolver {
  timeout_ms : Int32
  open : async (String) -> @http.ClientConnection
  slots : @async.Semaphore
  wait : async (Int32) -> Unit noraise
  now_ms : () -> Int64
  cooldowns : Map[String, BigInt]
}

///|
/// Set the positive timeout applied to each HTTP attempt, including body reads.
///
/// ```mbt check
/// test {
///   ignore(@doi.Resolver::new(timeout_ms=2000))
/// }
/// ```
pub fn Resolver::new(
  timeout_ms~ : Int32 = 10000,
) -> Resolver raise ConfigurationError {
  guard timeout_ms > 0 else { raise InvalidTimeout }
  {
    timeout_ms,
    open: open_https,
    slots: @async.Semaphore(2),
    wait: @async.sleep,
    now_ms: @async.now,
    cooldowns: Map([]),
  }
}

///|
/// One position in a resolution result. A missing normalized DOI means the input was invalid.
///
/// ```mbt check
/// async test {
///   let result : @doi.Resolution = @doi.Resolver::new().resolve("")
///   assert_eq(result.normalized_doi, None)
/// }
/// ```
pub struct Resolution {
  input_index : Int32
  duplicate_of : Int32?
  normalized_doi : String?
  outcome : Outcome
}

///|
/// Whether this DOI supplied usable CSL metadata.
///
/// ```mbt check
/// async test {
///   let outcome : @doi.Outcome = @doi.Resolver::new().resolve("").outcome
///   assert_true(outcome is Failed(_))
/// }
/// ```
pub enum Outcome {
  Resolved(Record)
  Failed(Failure)
}

///|
/// A diagnostic containing only classified information.
///
/// ```mbt check
/// async test {
///   guard @doi.Resolver::new().resolve("").outcome is Failed(failure) else {
///     fail("expected invalid input")
///   }
///   let failure : @doi.Failure = failure
///   assert_eq(failure.http_status, None)
/// }
/// ```
pub struct Failure {
  reason : FailureReason
  source : Source?
  http_status : Int32?
  retry_after_seconds : BigInt?
}

///|
/// The reason an input did not yield a CSL record.
///
/// ```mbt check
/// async test {
///   assert_true(
///     @doi.Resolver::new().resolve("").outcome
///     is Failed({ reason: InvalidInput, .. }),
///   )
/// }
/// ```
pub enum FailureReason {
  InvalidInput
  UnsafeDoiPath
  HttpStatus
  Cooldown
  UnsupportedService
  UntrustedRedirect
  RedirectLoop
  RedirectLimit
  InvalidCsl
  InvalidRecordDoi
  DoiConflict
  InvalidMediaType
  BodyTooLarge
  Transport
  InvalidHttpResponse
  Timeout
}

///|
/// A trusted service that participated in resolution.
///
/// ```mbt check
/// async test {
///   guard @doi.Resolver::new().resolve("").outcome is Failed(failure) else {
///     fail("expected invalid input")
///   }
///   let source : @doi.Source? = failure.source
///   assert_true(source is None)
/// }
/// ```
pub enum Source {
  DoiOrg
  Crossref
  DataCite
}

///|
/// Resolve one DOI without local Zotero state or credentials.
///
/// ```mbt check
/// async test {
///   let result = @doi.Resolver::new().resolve("not a DOI")
///   assert_true(result.outcome is Failed({ reason: InvalidInput, .. }))
/// }
/// ```
pub async fn Resolver::resolve(self : Resolver, input : String) -> Resolution {
  guard @duplicates.normalize_doi(input) is Valid(doi) else {
    return invalid_input(0)
  }
  {
    input_index: 0,
    duplicate_of: None,
    normalized_doi: Some(doi),
    outcome: self.resolve_doi(doi),
  }
}

///|
async fn Resolver::resolve_doi(self : Resolver, doi : String) -> Outcome {
  // A complete dot segment can be normalized away even when percent-encoded.
  if doi.split_once("/") is Some((_, "." | "..")) {
    return failure(UnsafeDoiPath)
  }
  let first : Target = { source: DoiOrg, path: doi_path(doi), }
  let visited : Set[String] = Set([first.source.host()])
  for target = first, redirects = 0, retries = 0, last_source = None, last_status = None {
    let (header, body) = match self.dispatch(target) {
      Cooling(ms) =>
        return failure(
          Cooldown,
          source?=last_source,
          status?=last_status,
          delay=rounded_seconds(ms),
        )
      Attempted(reply) =>
        match reply {
          Ok(reply) => reply
          Err(err) if err.retryable && retries < backoff.length() => {
            (self.wait)(backoff[retries])
            continue target,
              redirects,
              retries + 1,
              Some(target.source),
              err.status
          }
          Err(err) =>
            return failure(err.reason, source=target.source, status?=err.status)
        }
    }
    if retryable_status(header.code) {
      let valid_retry_after = self.record_retry_after(
        target.source,
        header.headers.get("Retry-After"),
      )
      let ms = self.remaining_ms(target.source)
      if ms > 30000N {
        return failure(
          Cooldown,
          source=target.source,
          status=header.code,
          delay=rounded_seconds(ms),
        )
      }
      if retries == backoff.length() {
        let delay = if valid_retry_after || ms > 0N {
          Some(rounded_seconds(ms))
        } else {
          None
        }
        return failure(
          HttpStatus,
          source=target.source,
          status=header.code,
          delay?,
        )
      }
      if !valid_retry_after && ms == 0N {
        (self.wait)(backoff[retries])
      }
      continue target,
        redirects,
        retries + 1,
        Some(target.source),
        Some(header.code)
    }
    if redirect_status(header.code) {
      match agency_target(doi, header.headers.get("Location")) {
        Err(reason) =>
          return failure(reason, source=target.source, status=header.code)
        Ok(next) => {
          guard !visited.contains(next.source.host()) else {
            return failure(
              RedirectLoop,
              source=target.source,
              status=header.code,
            )
          }
          guard redirects < 5 else {
            return failure(
              RedirectLimit,
              source=target.source,
              status=header.code,
            )
          }
          visited.insert(next.source.host())
          continue next,
            redirects + 1,
            retries,
            Some(target.source),
            Some(header.code)
        }
      }
    }
    if header.code == 200 {
      if !is_csl_media(header.headers) {
        return failure(InvalidMediaType, source=target.source, status=200)
      }
      return match body {
        Some(bytes) => parse_csl(bytes, target.source, doi)
        None => failure(BodyTooLarge, source=target.source, status=200)
      }
    } else {
      return failure(HttpStatus, source=target.source, status=header.code)
    }
  }
}

///|
fn failure(
  reason : FailureReason,
  source? : Source,
  status? : Int32,
  delay? : BigInt,
) -> Outcome {
  Failed({ reason, source, http_status: status, retry_after_seconds: delay, })
}

///|
/// The unmodified CSL JSON object and the trusted service that returned it.
///
/// ```mbt check
/// async test {
///   let result = @doi.Resolver::new().resolve("")
///   let record : @doi.Record? = match result.outcome {
///     Resolved(value) => Some(value)
///     Failed(_) => None
///   }
///   assert_true(record is None)
/// }
/// ```
pub struct Record {
  csl : Json
  source : Source
}

///|
/// Resolve inputs in their original order, sharing work for equivalent DOIs.
///
/// ```mbt check
/// async test {
///   let batch = @doi.Resolver::new().resolve_many([])
///   assert_eq(batch.length(), 0)
/// }
/// ```
pub async fn Resolver::resolve_many(
  self : Resolver,
  inputs : ArrayView[String],
) -> Array[Resolution] {
  let groups : Map[String, Array[Int32]] = Map([])
  let out = Array::makei(inputs.length(), index => {
    if @duplicates.normalize_doi(inputs[index]) is Valid(doi) {
      match groups.get(doi) {
        Some(indices) => indices.push(index)
        None => groups[doi] = [index]
      }
    }
    invalid_input(index)
  })
  @async.with_task_group(group => {
    for doi, indices in groups {
      group.spawn_bg(() => {
        let outcome = self.resolve_doi(doi)
        let first = indices[0]
        for index in indices {
          out[index] = {
            input_index: index,
            duplicate_of: if index == first {
              None
            } else {
              Some(first)
            },
            normalized_doi: Some(doi),
            outcome: if index == first {
              outcome
            } else {
              copy_outcome(outcome)
            },
          }
        }
      })
    }
  })
  out
}

///|
fn invalid_input(index : Int32) -> Resolution {
  {
    input_index: index,
    duplicate_of: None,
    normalized_doi: None,
    outcome: failure(InvalidInput),
  }
}
