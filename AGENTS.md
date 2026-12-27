# Zotctl development

- Keep the root MoonBit package usable as an SDK without CLI imports.
- Keep command parsing, terminal output and OS integration in `cmd/zotctl`.
- Put machine-readable results on stdout and diagnostics on stderr.
- Keep the demo and default tests offline. Do not use a personal Zotero
  library or the system credential store in tests.
- Target Native. Run `moon info && moon fmt`, review generated `.mbti`
  changes, then run `moon check --deny-warn`, `moon test` and
  `moon build --release`.
- Use Conventional Commits.
