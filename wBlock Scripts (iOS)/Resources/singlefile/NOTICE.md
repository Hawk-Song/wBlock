# Third-Party Notices (`Resources/singlefile/`)

This directory vendors core capture libraries from [Hawk-Song/SingleFile](https://github.com/Hawk-Song/SingleFile) (commit `e0a7dc17`, forked from [gildas-lormeau/SingleFile](https://github.com/gildas-lormeau/SingleFile)) and Mozilla Readability.

## SingleFile / `single-file-core` (AGPL-3.0-or-later)

- **Files**:
  - `single-file.js`
  - `single-file-frames.js`
  - `single-file-bootstrap.js`
  - `single-file-hooks-frames.js`
  - `single-file-zip.min.js`
  - `single-file-z-worker.js`
- **Copyright**: Copyright (c) Gildas Lormeau and SingleFile contributors
- **License**: GNU Affero General Public License v3.0 or later (see `LICENSE-AGPL-3.0.txt`).
  Combined with wBlock (GPL-3.0) pursuant to GPL-3.0 Section 13.
- **Modifications (2026-12-13)**:
  - `single-file-hooks-frames.js`: wrapped in an early bailout guard that returns immediately without patching any browser prototypes on Cloudflare challenge frames (`challenges.cloudflare.com`, `*.challenges.cloudflare.com`, and `/cdn-cgi/challenge*`).

## Mozilla Readability (Apache-2.0)

- **Files**:
  - `Readability.js`
  - `Readability-readerable.js`
- **Copyright**: Copyright (c) Mozilla Foundation and Readability contributors
- **License**: Apache License, Version 2.0 (see license header inside each file).
