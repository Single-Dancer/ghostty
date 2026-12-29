# Local Markdown tracker

Use `.scratch/<feature-slug>/` for each feature. Publishing means writing local Markdown. Do not create remote issues or pull requests.

- Keep one spec in `spec.md`.
- Write one ticket per file in `issues/NN-<slug>.md`, starting at `01`.
- Record any requested label near the top as `Status: <label>`.
- Append comments under `## Comments`.
- Read a ticket by path or by number within its feature.

## Wayfinding

Keep `map.md` in the feature directory. Each child ticket contains its question, a `Type:` of `research`, `prototype`, `grilling` or `task`, and any dependencies as `Blocked by: 01, 02`.

Choose the lowest-numbered open, unclaimed ticket whose dependencies are all resolved. Save `Status: claimed` before starting. Append the result under `## Answer`, set `Status: resolved`, then add a summary and link under `## Decisions so far` in `map.md`.
