///|
test "Resolver::new rejects nonpositive attempt timeouts offline" {
  let result = Ok(@doi.Resolver::new(timeout_ms=0)) catch { e => Err(e) }
  assert_true(result is Err(@doi.InvalidTimeout))
}

///|
async test "Resolver::resolve rejects invalid input without a request" {
  let resolver = @doi.Resolver::new()
  let result = resolver.resolve("not a DOI")
  assert_eq(result.normalized_doi, None)
  guard result.outcome is Failed(failure) else { fail("accepted invalid DOI") }
  assert_true(failure.reason is InvalidInput)
  assert_true(failure.source is None)
  assert_eq(failure.http_status, None)
}

///|
async test "Resolver::resolve_many returns an empty batch without network access" {
  assert_eq(@doi.Resolver::new().resolve_many([]).length(), 0)
}
