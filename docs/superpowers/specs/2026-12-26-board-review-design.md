# Board review fixes

The acceptance examples live on the karr board: k385, k388, k390 through k400. The scope is all thirteen, including merging append-only activity logs on pull. The goal is to preserve independent work across clones, refuse ambiguous imports, and ensure a selection or a run acts only on the intended board and cards. No new CLI, storage format, or dependencies.

## Approaches

* k385: keep identity by role and email (ADR 0001). Instead of adding per-clone refs, join proven appends relative to the reconciled mirror, retaining the shared prefix once and the multiplicity of independent events. If not demonstrably lossless, park and warn as before. Respect rotation, and never let a retry duplicate the merged data.
* k390: reuse the guarded board transport (ADR 0008) for the fleet with its own mirror. A preceding fetch alone leaves a race. Send only changes with their remote expectations, including creates and deletes. If publication loses, report it and never execute a lost claim. Keep no-remote, partial acceptance and denial handling.
* k391, k393: skip one board visibly on a failed refresh instead of trusting an old snapshot. An automatic tick with execution configured should learn a remote enable without manual intervention. Refresh parked boards once per such tick; preserve absolute disable, local-only operation and read-only views. Keep unrelated boards running.
* k388, k392: preflight all frontmatter ids as canonical positive decimals, unique across the view. Reject the entire view with filenames before the first write. Do not repair ids based on filenames or silently discard data.
* k394, k395: respect present string filters including `0`, without changing numeric limit semantics; derive the claim name from the selected directory using the existing helper.
* k396, k397: isolate the fixtures, not the production code. Skip only a case whose required listener is unavailable.
* k398–k400: match the claim, ref and import examples to actual behavior. Support both hardlinked and independent copies of shipped skills; verify parity, not inodes.

Use disposable repositories. Run only focused regressions during development. Review the combined diff, build, and run the complete suite once at the end. No release or code push.
