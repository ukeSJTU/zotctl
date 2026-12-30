///|
fn main {
  let resolver = @doi.Resolver::new(timeout_ms=3000)
  // Invalid synthetic DOI inputs keep the example entirely offline.
  for result in resolver.resolve_many(["not a DOI", ""]) {
    let index = result.input_index
    match result.outcome {
      Resolved(record) =>
        println("\{index}: \{record.source.host()}: \{record.csl.stringify()}")
      Failed({ reason: InvalidInput, .. }) =>
        println("\{index}: invalid DOI (no request)")
      Failed({ reason: InvalidRecordDoi | DoiConflict, .. }) =>
        println("\{index}: review DOI metadata")
      Failed(_) => println("\{index}: resolution failed")
    }
  }
}
