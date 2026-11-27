# Third-party notices

Nora's ring core (`core/`) vendors and extends MIT-licensed code from two projects:

- **open_oura** — https://github.com/Th0rgal/open_oura (rev `4f7957d`)
  `oura-protocol`, `oura-link`, `oura-analysis` — see `core/LICENSE-open_oura`.
- **open_health** — https://github.com/Th0rgal/open_health
  `oura-summary`, the patched `oura-store`, and the FFI layer that `nora-core`
  grew from — see `core/LICENSE-open_health`.

Local changes to vendored crates are kept minimal and listed here:

- `oura-link`: `parse_live_hr_frame` and `parse_acm_frame` made `pub` (used by
  `nora-core::live`).
- Git dependencies rewritten to workspace path dependencies.

Nora is not affiliated with or endorsed by Oura Health Oy.
