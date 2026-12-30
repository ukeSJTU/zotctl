///|
test "normalize_doi distinguishes missing, invalid, and canonical bare DOI" {
  assert_true(@duplicates.normalize_doi(" \t ") is Missing)
  assert_true(@duplicates.normalize_doi("12.42/foo") is Invalid)
  assert_true(@duplicates.normalize_doi("10./foo") is Invalid)
  assert_true(@duplicates.normalize_doi("10.42/") is Invalid)
  assert_true(@duplicates.normalize_doi("10.42/F OO") is Invalid)
  assert_true(@duplicates.normalize_doi("10.42/F\u{0085}OO") is Invalid)
  assert_true(@duplicates.normalize_doi("10.42/F\u{0000}OO") is Invalid)
  assert_true(
    @duplicates.normalize_doi(" 10.42/Ab%2F+É. ") is Valid("10.42/ab%2f+É."),
  )
}

///|
test "normalize_doi accepts the doi prefix case insensitively without decoding bare data" {
  assert_true(
    @duplicates.normalize_doi(" DoI: \t10.42/Ab%2F ") is Valid("10.42/ab%2f"),
  )
  assert_true(@duplicates.normalize_doi("doi: ") is Invalid)
  assert_true(@duplicates.normalize_doi("doi :10.42/foo") is Invalid)
}

///|
test "normalize_doi decodes only the path of exact DOI URL authorities once" {
  assert_true(
    @duplicates.normalize_doi(
      "HTTPS://DOI.ORG/10.42%2FA%252f+B?!query#fragment",
    )
    is Valid("10.42/a%2f+b"),
  )
  assert_true(
    @duplicates.normalize_doi("http://dx.doi.org/10.42/%C3%89!")
    is Valid("10.42/É!"),
  )
  assert_true(
    @duplicates.normalize_doi("https://doi.org/10.42/A%3F%23.")
    is Valid("10.42/a?#."),
  )
  for
    value in [
      "https://doi.org.evil/10.42/foo", "https://evil.doi.org/10.42/foo", "https://me@doi.org/10.42/foo",
      "https://doi.org:443/10.42/foo", "ftp://doi.org/10.42/foo", "https://doi.org/10.42/%ZZ",
      "https://doi.org/10.42/%", "https://doi.org/10.42/%FF", "https://doi.org/10.42/%20",
    ] {
    assert_true(@duplicates.normalize_doi(value) is Invalid, msg=value)
  }
}
