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
/// Whether this record has a usable title, first author and year for matching.
///
/// ```mbt check
/// test {
///   let input = @duplicates.MatchInput::new(
///     title="Example",
///     first_author="Lee",
///     date="2026",
///   )
///   assert_true(input.has_metadata())
/// }
/// ```
pub fn MatchInput::has_metadata(self : MatchInput) -> Bool {
  self.metadata is Some(_)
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
/// `selected` requires at least one selected endpoint; `crossing` requires
/// exactly one. Set `exact_doi` to false when exact DOI lookups are separate.
///
/// ```mbt check
/// test {
///   let input = @duplicates.MatchInput::new(doi="10.42/Foo")
///   let pairs = @duplicates.find_matches([input, input])
///   assert_true(pairs is [{ first: 0, second: 1, kind: ExactDoi, }])
/// }
/// ```
pub fn find_matches(
  inputs : ArrayView[MatchInput],
  selected~ : (Int32) -> Bool = _ => true,
  exact_doi~ : Bool = true,
  crossing~ : Bool = false,
) -> Array[MatchPair] {
  let by_doi : Map[String, PairPositions] = Map([])
  let by_metadata : Map[(String, String, String), MetadataBucket] = Map([])
  let pairs = []
  for position, input in inputs {
    let current_selected = selected(position)
    fn add(positions : PairPositions, kind : MatchKind) -> Unit {
      if !current_selected || !crossing {
        for first in positions.selected {
          pairs.push({ first, second: position, kind, })
        }
      }
      if current_selected {
        for first in positions.other {
          pairs.push({ first, second: position, kind, })
        }
      }
    }
    if exact_doi && input.doi is Valid(doi) {
      let positions = by_doi.get_or_init(doi, PairPositions::empty)
      add(positions, ExactDoi)
      positions.push(position, current_selected)
    }
    if input.metadata is Some(metadata) {
      let bucket = by_metadata.get_or_init(metadata, () => {
        seen: PairPositions::empty(),
        missing: PairPositions::empty(),
      })
      let missing = input.doi is Missing
      add(if missing { bucket.seen } else { bucket.missing }, MetadataCandidate)
      bucket.seen.push(position, current_selected)
      if missing {
        bucket.missing.push(position, current_selected)
      }
    }
  }
  pairs.sort_by_key(pair => (pair.first, pair.second))
  pairs
}

///|
priv struct PairPositions {
  selected : Array[Int32]
  other : Array[Int32]
}

///|
fn PairPositions::empty() -> PairPositions {
  { selected: [], other: [], }
}

///|
fn PairPositions::push(
  self : PairPositions,
  position : Int32,
  selected : Bool,
) -> Unit {
  if selected {
    self.selected.push(position)
  } else {
    self.other.push(position)
  }
}

///|
priv struct MetadataBucket {
  seen : PairPositions
  missing : PairPositions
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
