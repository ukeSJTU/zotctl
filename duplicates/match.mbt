///|
/// Metadata for one bibliography, independent of a library or item key.
///
/// ```mbt check
/// test {
///   let input : @duplicates.MatchInput = @duplicates.MatchInput::new()
///   assert_true(input.doi is Missing)
/// }
/// ```
pub struct MatchInput {
  doi : Doi
  priv metadata : (String, String, String)?
}

///|
/// Prepare raw metadata for offline matching. Supply the first author's surname
/// or full institution name; if unavailable, leave `first_author` empty.
///
/// ```mbt check
/// test {
///   let input = @duplicates.MatchInput::new(doi="10.42/Bibliography")
///   assert_true(input.doi is Valid("10.42/bibliography"))
/// }
/// ```
pub fn MatchInput::new(
  doi~ : String = "",
  title~ : String = "",
  first_author~ : String = "",
  date~ : String = "",
) -> MatchInput {
  let title = fold_metadata(title)
  let author = fold_metadata(first_author)
  let metadata = match @sdk.bibliographic_year(date) {
    Some(year) if !title.is_empty() && !author.is_empty() =>
      Some((title, author, year))
    _ => None
  }
  { doi: normalize_doi(doi), metadata, }
}

///|
fn fold_metadata(value : String) -> String {
  let out = StringBuilder()
  let mut any = false
  let mut space = false
  for c in value {
    if c.is_whitespace() {
      space = any
    } else {
      if space {
        out.write_char(' ')
      }
      out.write_char(ascii_lower_char(c))
      any = true
      space = false
    }
  }
  out.to_string()
}

///|
/// Evidence shared by one pair of bibliographies.
///
/// ```mbt check
/// test {
///   let exact = (kind : @duplicates.MatchKind) => kind is ExactDoi
///   ignore(exact)
/// }
/// ```
pub enum MatchKind {
  ExactDoi
  MetadataCandidate
}

///|
/// One match between two distinct, zero-based input positions.
///
/// ```mbt check
/// test {
///   let positions = (pair : @duplicates.MatchPair) => (pair.first, pair.second)
///   ignore(positions)
/// }
/// ```
pub struct MatchPair {
  first : Int32
  second : Int32
  kind : MatchKind
}

///|
/// Find pairwise evidence without choosing a winner or merging entries.
/// Pairs are ordered by smallest input position, then by partner position.
///
/// ```mbt check
/// test {
///   let input = @duplicates.MatchInput::new(doi="10.42/Foo")
///   let pairs = @duplicates.find_matches([input, input])
///   assert_true(pairs is [{ first: 0, second: 1, kind: ExactDoi, }])
/// }
/// ```
pub fn find_matches(inputs : ArrayView[MatchInput]) -> Array[MatchPair] {
  let by_doi : Map[String, Array[Int32]] = Map([])
  let pairs = []
  for position, input in inputs {
    if input.doi is Valid(doi) {
      let others = by_doi.get_or_init(doi, () => [])
      for first in others {
        pairs.push({ first, second: position, kind: ExactDoi, })
      }
      others.push(position)
    }
  }
  let by_metadata : Map[(String, String, String), MetadataBucket] = Map([])
  for position, input in inputs {
    if input.metadata is Some(metadata) {
      let bucket = by_metadata.get_or_init(metadata, () => {
        seen: [],
        missing: [],
      })
      let missing = input.doi is Missing
      let others = if missing { bucket.seen } else { bucket.missing }
      for first in others {
        pairs.push({ first, second: position, kind: MetadataCandidate, })
      }
      bucket.seen.push(position)
      if missing {
        bucket.missing.push(position)
      }
    }
  }
  pairs.sort_by_key(pair => (pair.first, pair.second))
  pairs
}

///|
priv struct MetadataBucket {
  seen : Array[Int32]
  missing : Array[Int32]
}

///|
/// Prepare matching input from root SDK bibliography metadata. The first
/// creator with the `author` role supplies the name; a blank name stays blank.
///
/// ```mbt check
/// test {
///   let prepare : (@sdk.BibliographicData) -> @duplicates.MatchInput = data => {
///     @duplicates.MatchInput::from_bibliography(data)
///   }
///   ignore(prepare)
/// }
/// ```
pub fn MatchInput::from_bibliography(
  data : @sdk.BibliographicData,
) -> MatchInput {
  let first_author = for creator in data.creators {
    match creator {
      Person("author", _, last) => break last
      Institution("author", name) => break name
      _ => ()
    }
  } nobreak {
    ""
  }
  MatchInput::new(
    doi=data.doi.unwrap_or(""),
    title=data.title,
    date=data.date,
    first_author~,
  )
}
