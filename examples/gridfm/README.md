# GridFM / PowerModels.jl DC contingency consumer spike

This is an isolated, opt-in consumer experiment. It is not part of the PowerIO
package test target and adds no dependencies to the PowerIO.jl package itself.

It exercises the current GridFM solver boundary with PowerIO-prepared
post-outage inputs. It intentionally starts with the narrow, defensible case:
a default network-derived `DcPfInstance` and branch in-service updates only.
It does **not** claim that `to_powermodels(DcPfInstance)` is lossless: the
current exchange writer emits the underlying network and reports that
calculation-specific data is omitted.

## Run

From the PowerIO.jl repository root:

```sh
julia --project=examples/gridfm -e 'using Pkg; Pkg.develop(path=pwd()); Pkg.instantiate()'
julia --project=examples/gridfm examples/gridfm/dc_contingency_powermodels.jl
```

The script needs Julia 1.10+, PowerModels 0.21, Ipopt and a working PowerIO C
library (the same setup required by the PowerIO.jl tests).

## What it checks

- Every outage starts from a fresh round-trip of the same immutable base module.
- The outage uses a stable `ComponentId`, not a table row or display label.
- The exact updated network is used both to construct a `DcPfInstance` and to
  create the PowerModels data dictionary.
- The PowerIO base module remains byte-identical after preparing all siblings.
- Two cases may share the same display label but have distinct stable IDs.
- The PowerModels result is mapped back to stable bus/branch identities and
  SI engineering units (MW and degrees), retaining the bus/branch axes.
- Replies can arrive in reverse order and are canonicalized by case ID and
  verified input digest. A relabeled reply, duplicate, missing, or unknown ID
  is rejected.
- A preparation failure is retained as that case's outcome and does not
  prevent successful sibling runs.

## Known gap exposed by this path

PowerIO.jl can read `DcPfSolution`, but it currently has no public Julia
constructor that turns PowerModels outputs into a `DcPfSolution`. This script
therefore keeps the PowerModels measurements as a downstream payload. That is
a concrete item to discuss with Sam and Fred before deciding whether the new
portable report needs a solver-neutral solution-construction entry point or
whether reports should carry a different portable result representation.

The test is not yet claimed as executed. It is source-reviewed and awaits a
Julia/PowerModels/Ipopt run in a configured environment.
