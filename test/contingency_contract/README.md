# PowerModels.jl DC-contingency consumer qualification

This is a downstream experiment for the PowerIO `powerio-prob` DC-contingency
input/report proposal. It deliberately uses only the existing PowerIO Julia
binding API: no new PowerIO Julia wrapper, C ABI entry point, serialized IR
shape, or default-facade export is introduced.

The experiment starts from MATPOWER case9 and:

1. Builds a typed `DcPfInstance` using `to_dc_pf_instance`.
2. Creates independent input copies through the existing PowerIO IR round trip.
3. Applies outage actions by persistent `ComponentId` using `apply_updates!`.
4. Maps each prepared branch state to the originating module's PowerModels
   branch table, checking bus endpoints and branch impedance before mapping.
5. Runs PowerModels.jl 0.21.6 `compute_dc_pf` and
   `calc_branch_flow_dc` for connected cases.
6. Preserves duplicate display labels with distinct IDs, request positions,
   original bus/branch axes, unresolved failures, and an islanding control.
7. Delivers results in reverse order and restores the requested order by
   stable identity; a wrong same-name outage is a numerical negative control.

The report assembly here is a consumer-side test fixture, not an implementation
of the PowerIO Rust report type in Julia. Sam's #982 decision keeps PowerIO
bindings and IR unchanged for this proposal. This path therefore informs the
portable input/measurement contract without claiming that Julia can currently
construct or deserialize the Rust `DcContingencyReport` directly.

Run from the PowerIO.jl repository after building a compatible C ABI:

```bash
POWERIO_CAPI=/path/to/libpowerio_capi.so julia -e '
using Pkg
Pkg.activate(temp=true)
Pkg.develop(Pkg.PackageSpec(path=pwd()))
Pkg.add(Pkg.PackageSpec(name="PowerModels", version="0.21.6"))
include("test/contingency_contract/runtests.jl")
'
```

The CI workflow runs this on the current stable Julia version against the
pinned PowerIO feature branch and the existing C ABI. The companion branch file
points to `feat/dc-contingency-prob-api`; each run checks out the current head of
that branch, so a new PowerIO commit is tested by a new downstream run.
