# OpenGlasses simulator checks

The working primary iPhone is `ci-OpenGlasses-iPhone`, device
`A86BCF14-B009-4600-BB0B-B96341D39170`. The original phone and its existing data
remain preserved as `ci-OpenGlasses-iPhoneOld`, device
`A5E302B9-7202-4C2C-BE4B-B2B7D0DD3CD4`. The current owner choice is to use the
working phone for the manual check and preserve the original without another
boot attempt as part of this correction. Neither phone needs erasing or remapping.
A simulator check does not require another app release; the build 35 release
evidence remains tied to source `7e19f3f2175067aa8b3f0d6aa9fa7503b9bd480b`.

The Forgejo workflow `.forgejo/workflows/forit-macos-simulator.yml` runs
when the workflow changes on protected main or by manual dispatch on main.
The isolated Mini runner acquires the whole-job slot and uses
`/Users/Shared/ci-sim/ci-sim-lane.sh --lane OpenGlasses`. It checks ownership,
waits for boot readiness, records state and attempts shutdown of A86 even
on failure. Inspect the run log and final device list before retrying.
The job allows 90 minutes including admission and cleanup, with a 20-minute
first-boot allowance. A Booted state alone does not establish readiness.

## Release custody

The former `submit-for-review.yml` is retired. The release operator uses
the protected-main mini-build route `OpenGlasses / ios` at the accepted SHA
for build and TestFlight delivery. App Store review submission is a separate
operator action at the next authorized release. The TestFlight script does
not submit for review. Forgejo receives no signing or App Store credentials.

## Completed original-phone attempt

The separately authorized [original phone run](https://github.com/ForITLLC/OpenGlasses/actions/runs/41648686103)
used source `85c588762bf5d5bc8d93e410020c7a4e239b18a2` on November 3. After
1514 seconds of normal gate waiting, A5 was admitted and reached the simulator's
Booted state at 14:20:41 UTC. Its boot-status wait reached the 1200-second limit
at 14:40:41 UTC, and the helper reported that runtime data migration had not
finished. The job completed with failure at 14:40:53 UTC; Booted state did not
establish successful migration or readiness.

The always-run shutdown succeeded. The final device list showed A5 Shutdown
under its original name, with A86 still the primary iPhone. The helper left the
reported nonempty shared WAL unchanged; this observation does not establish the
cause of the migration failure or prove every data file's integrity. for-dev
owns any separate Mini migration diagnosis. This completed attempt is retained
as evidence, not repeated by the working-phone workflow correction.
