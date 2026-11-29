# Aggregate script validation

These timestamped aggregate folders were created while validating the new script against previously saved smoke runs. They are not full-plan results.

- `aggregate-20261129T102428Z` uses the Windows decimal-comma format; do not use it for plotting.
- `aggregate-20261129T102556Z`, `aggregate-20261129T103544Z`, and `aggregate-20261129T103637Z` are intermediate validation outputs from before the final grouping and plan filter.
- `aggregate-20261129T103855Z` is the latest validation output, explicitly generated with `-IncludeSmokeRuns`. It is still only smoke data.

After Phase 1 and Phase 2, run `.\aggregate-salc-results.ps1` without `-IncludeSmokeRuns`. The default includes only full-plan metadata (`phase1`, `phase2`, or `full`) and writes a new aggregate folder.
- ggregate-20261129T104420Z is a default-filter check made before Phase 1/2; it contains no full-plan data.
