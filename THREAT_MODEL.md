# threemf threat model

Protect the availability of Finder, Quick Look and `mdworker`, the contents of local
files, and the integrity of previews, cached images and indexed metadata. A file can
reach a parser by appearing in a folder, without the user explicitly opening it.
Treat all archive members, model names, toolpaths, sidecars and cached PNGs as untrusted.

## Entry points and boundaries

- Quick Look and thumbnail extensions receive file URLs from macOS. Spotlight calls
  the importer through its C bridge. The importer excludes `Scene/` from its build.
- The sandboxed host and App Intents process user-selected files. Keep access to
  security-scoped URLs paired with the operation that needs it. Finder Sync hands
  selected URLs to external apps; their behavior is outside this boundary.
- The CLI runs with the caller's permissions and a separate resource profile. It
  writes thumbnails to the requested output. G-code is data, never executed.
- The HUD, Spotlight, terminal and thumbnail cache are distinct outputs. Metadata
  can persist in the index and rendered pixels can outlive the original file.

## Controls and limits

`BoundedFileReader`, `ThreeMFArchive` and `ResourceLimits` constrain input sizes,
directory scans and retained geometry. XML declaration, depth and count checks
limit parser work. `SafePNGValidator` checks image dimensions before decoding;
`UntrustedTextSanitizer` bounds display strings. `ParseCancellation` provides
cooperative cancellation, not a hard CPU or process-memory quota.

Treat a successful preview as a partial representation, not file certification.
Optional metadata may be omitted, a toolpath may be sampled, and a PNG fallback
can differ from the model. Signing, notarization, dependency pins and release
provenance concern the software distribution, not the trustworthiness of input.
