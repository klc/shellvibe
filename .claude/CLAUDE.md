<!-- CODEGRAPH_START -->
## CodeGraph

In repositories indexed by CodeGraph (a `.codegraph/` directory exists at the repo root), reach for it BEFORE grep/find or reading files when you need to understand or locate code:

- **MCP tool** (when available): `codegraph_explore` answers most code questions in one call — the relevant symbols' verbatim source plus the call paths between them, including dynamic-dispatch hops grep can't follow. Name a file or symbol in the query to read its current line-numbered source. If it's listed but deferred, load it by name via tool search.
- **Shell** (always works): `codegraph explore "<symbol names or question>"` prints the same output.

If there is no `.codegraph/` directory, skip CodeGraph entirely — indexing is the user's decision.
<!-- CODEGRAPH_END -->

## Generated sources

CI runs `dart run build_runner build && git diff --exit-code` and fails on any
stale `*.g.dart` file. Riverpod providers carry a hash of the source they read,
so changing a `@riverpod` function or anything it reads (for example adding a
dependency to a provider) changes its `.g.dart` too. Before every commit that
touches `lib/`, run `dart run build_runner build` and commit whatever it changes.
