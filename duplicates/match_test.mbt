///|
test "find_matches emits every exact DOI pair once with input positions" {
  let inputs = [
    @duplicates.MatchInput::new(doi="10.42/example"),
    @duplicates.MatchInput::new(doi=""),
    @duplicates.MatchInput::new(doi="https://doi.org/10.42/EXAMPLE"),
    @duplicates.MatchInput::new(doi="doi:10.42/example"),
    @duplicates.MatchInput::new(doi="10.42/other"),
  ]
  let pairs = @duplicates.find_matches(inputs)
  assert_eq(pairs.map(pair => (pair.first, pair.second)), [
    (0, 2),
    (0, 3),
    (2, 3),
  ])
  assert_true(pairs.iter().all(pair => pair.kind is ExactDoi))
}

///|
test "find_matches requires genuinely missing DOI for metadata and never closes a chain" {
  fn input(doi : String) -> @duplicates.MatchInput {
    @duplicates.MatchInput::new(
      doi~,
      title="The Study",
      first_author="Smith",
      date="2024",
    )
  }
  let pairs = @duplicates.find_matches([
    input("10.42/A"),
    input(""),
    input("10.42/B"),
    input("bad DOI"),
    input("10.42/A"),
  ])
  assert_eq(pairs.map(pair => (pair.first, pair.second)), [
    (0, 1),
    (0, 4),
    (1, 2),
    (1, 3),
    (1, 4),
  ])
  assert_true(
    pairs.map(pair => pair.kind)
    is [
      MetadataCandidate,
      ExactDoi,
      MetadataCandidate,
      MetadataCandidate,
      MetadataCandidate,
    ],
  )
}

///|
test "find_matches can emit only selected metadata and cross-set evidence" {
  let named = @duplicates.MatchInput::new(
    doi="10.42/example",
    title="Study",
    first_author="Lee",
    date="2026",
  )
  let missing = @duplicates.MatchInput::new(
    title="Study",
    first_author="Lee",
    date="2026",
  )
  let inputs = [named, named, missing, named, missing]
  let metadata = @duplicates.find_matches(
    inputs,
    selected=i => i == 2,
    exact_doi=false,
  )
  assert_eq(metadata.map(pair => (pair.first, pair.second)), [
    (0, 2),
    (1, 2),
    (2, 3),
    (2, 4),
  ])
  assert_true(metadata.iter().all(pair => pair.kind is MetadataCandidate))
  let crossing = @duplicates.find_matches(
    inputs,
    selected=i => i < 2,
    crossing=true,
  )
  assert_eq(crossing.map(pair => (pair.first, pair.second)), [
    (0, 2),
    (0, 3),
    (0, 4),
    (1, 2),
    (1, 3),
    (1, 4),
  ])
}

///|
test "Selective metadata matching does not enumerate unrelated dense library pairs" {
  let duplicate = @duplicates.MatchInput::new(
    doi="10.42/dense",
    title="Dense",
    first_author="Lee",
    date="2026",
  )
  let missing = @duplicates.MatchInput::new(
    title="Dense",
    first_author="Lee",
    date="2026",
  )
  let input = @duplicates.MatchInput::new(
    title="Separate",
    first_author="Lee",
    date="2026",
  )
  let records = Array::makei(20001, i => {
    if i == 0 {
      input
    } else if i % 2 == 0 {
      duplicate
    } else {
      missing
    }
  })
  assert_true(
    @duplicates.find_matches(records, selected=i => i == 0, exact_doi=false).is_empty(),
  )
}

///|
test "find_matches folds only whitespace and ASCII case in a complete, dated tuple" {
  let dates = [
    "120245 invalid; May 2024", "2024 then 2025", "2025 then 2024", "120245", "2024",
    "2024", "2024", "2024", "2024",
  ]
  let titles = [
    " L'Étude\u{2003}\t ONE ", "l'Étude one", "l'Étude one", "l'Étude one", "l'étude one",
    "l'Étude one!", "one l'Étude", "", "l'Étude one",
  ]
  let inputs = Array::makei(dates.length(), i => {
    @duplicates.MatchInput::new(
      title=titles[i],
      first_author=if i == 0 {
        " VAN\u{00A0} DYKE "
      } else if i == 8 {
        " "
      } else {
        "van dyke"
      },
      date=dates[i],
    )
  })
  let pairs = @duplicates.find_matches(inputs)
  assert_true(pairs is [{ first: 0, second: 1, kind: MetadataCandidate, }])
}
