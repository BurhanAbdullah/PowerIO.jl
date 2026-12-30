using PowerIO
using PowerModels
using Ipopt
using JuMP
using JSON3
using SHA
using Test

const CASE_PATH = normpath(joinpath(@__DIR__, "..", "..", "test", "data", "case9.m"))
const PM_SOLVER = optimizer_with_attributes(
    Ipopt.Optimizer,
    "tol" => 1e-6,
    "print_level" => 0,
    "max_iter" => 1000,
)

struct CaseSpec
    id::String
    label::String
    position::Int
    branch_id::String
end

struct PreparedCase
    spec::CaseSpec
    network_module::PioModule{BalancedNetwork}
    instance_module::PioModule{DcPfInstance}
    pm_data::Dict{String,Any}
    input_digest::String
end

struct CaseOutcome
    case_id::String
    label::String
    position::Int
    input_digest::Union{String,Nothing}
    status::Symbol
    detail::String
    payload::Union{NamedTuple,Nothing}
end

function canonical_json(value)
    if value isa AbstractDict
        keys_sorted = sort!(collect(keys(value)); by=string)
        return "{" * join(
            (JSON3.write(string(key)) * ":" * canonical_json(value[key]) for key in keys_sorted),
            ",",
        ) * "}"
    elseif value isa AbstractVector || value isa Tuple
        return "[" * join((canonical_json(item) for item in value), ",") * "]"
    else
        return JSON3.write(value)
    end
end

input_digest(data) = bytes2hex(sha256(canonical_json(data)))

function fresh_network_module(base_ir::String)
    module = deserialize(IOBuffer(base_ir))
    module isa PioModule{BalancedNetwork} ||
        error("expected a BalancedNetwork module, found $(typeof(module.value))")
    return module
end

function prepare_case(base_ir::String, spec::CaseSpec)
    network_module = fresh_network_module(base_ir)
    update = set_branch_in_service(ComponentId("branch", spec.branch_id), false)
    apply_updates!(network_module, [update])

    instance_module = to_dc_pf_instance(network_module)
    instance_net = instance_module.value.network
    network_net = network_module.value

    row = findfirst(branch -> branch.component_id == spec.branch_id, network_net.branches)
    row === nothing && error("branch $(spec.branch_id) disappeared after update")
    @assert !network_net.branches[row].in_service
    @assert !instance_net.branches[row].in_service
    @assert length(instance_net.buses) == length(network_net.buses)
    @assert length(instance_net.branches) == length(network_net.branches)

    # The GridFM path needs a PowerModels dictionary. Export the same updated
    # balanced network from which the default DcPfInstance was just built.
    # Do not export the DcPfInstance itself: the writer intentionally emits
    # only its network and reports omitted calculation data.
    pm_data = to_powermodels(network_module)
    @assert get(pm_data, "per_unit", false) == true
    digest = input_digest(pm_data)

    # The individual input survives the PowerIO IR round trip. This is a
    # consumer-level check; it does not claim that a new contingency collection
    # type or report has been implemented.
    restored = deserialize(IOBuffer(serialize(instance_module).text))
    @assert restored isa PioModule{DcPfInstance}
    @assert length(restored.value.network.branches) == length(instance_net.branches)
    @assert !restored.value.network.branches[row].in_service

    return PreparedCase(spec, network_module, instance_module, pm_data, digest)
end

function stable_branch_keys(data::Dict{String,Any})
    rows = get(data, "branch", Dict{String,Any}())
    mapping = Dict{String,String}()
    for (key, row) in rows
        source_id = get(row, "source_id", nothing)
        source_id === nothing && error("PowerModels branch row $key has no PowerIO source_id")
        length(source_id) >= 2 || error("invalid source_id on PowerModels branch row $key")
        string(source_id[1]) == "branch" || error("unexpected branch source_id on row $key")
        id = string(source_id[2])
        haskey(mapping, id) && error("duplicate PowerModels source branch identity $id")
        mapping[id] = string(key)
    end
    return mapping
end

function solve_powermodels(case::PreparedCase)
    data = deepcopy(case.pm_data)
    branch_keys = stable_branch_keys(data)

    result = PowerModels.solve_dc_pf(data, PM_SOLVER)
    termination = string(result["termination_status"])
    termination == "LOCALLY_SOLVED" ||
        return CaseOutcome(case.spec.id, case.spec.label, case.spec.position,
            case.input_digest, :not_converged, termination, nothing)

    PowerModels.update_data!(data, result["solution"])
    branch_flows = PowerModels.calc_branch_flow_dc(data)["branch"]
    result["solution"]["branch"] = branch_flows

    base_mva = Float64(data["baseMVA"])
    branch_order = String[branch.component_id for branch in case.network_module.value.branches]
    bus_ids = Int[bus.id for bus in case.network_module.value.buses]
    generator_order = String[generator.component_id for generator in case.network_module.value.generators]
    all(id -> haskey(branch_keys, id), branch_order) ||
        error("PowerModels export does not cover the complete PowerIO branch identity axis")

    # PowerIO's DC solution convention is terminal power into the branch.
    # Reconstruct bus net active injections from those terminal flows.
    bus_injections = Dict(bus_id => 0.0 for bus_id in bus_ids)
    branch_from = Dict{String,Float64}()
    branch_to = Dict{String,Float64}()
    for (branch_id, pm_key) in branch_keys
        network_row = data["branch"][pm_key]
        solved_row = branch_flows[pm_key]
        p_from = Float64(solved_row["pf"]) * base_mva
        p_to = Float64(solved_row["pt"]) * base_mva
        from_bus = Int(round(network_row["f_bus"]))
        to_bus = Int(round(network_row["t_bus"]))
        bus_injections[from_bus] += p_from
        bus_injections[to_bus] += p_to
        branch_from[branch_id] = p_from
        branch_to[branch_id] = p_to
    end

    bus_solution = result["solution"]["bus"]
    bus_angle_deg = Dict{Int,Float64}()
    for (pm_key, network_row) in data["bus"]
        bus_id = Int(round(network_row["bus_i"]))
        bus_angle_deg[bus_id] = rad2deg(Float64(bus_solution[pm_key]["va"]))
    end

    generator_keys = Dict{String,String}()
    for (key, row) in get(data, "gen", Dict{String,Any}())
        source_id = get(row, "source_id", nothing)
        source_id === nothing && error("PowerModels generator row $key has no PowerIO source_id")
        length(source_id) >= 2 || error("invalid generator source_id on row $key")
        string(source_id[1]) == "generator" || error("unexpected generator source_id on row $key")
        generator_keys[string(source_id[2])] = string(key)
    end
    all(id -> haskey(generator_keys, id), generator_order) ||
        error("PowerModels export does not cover the complete PowerIO generator identity axis")
    generator_solution = get(result["solution"], "gen", nothing)
    generator_active_power = generator_solution === nothing ? nothing :
        [Float64(generator_solution[generator_keys[id]]["pg"]) * base_mva for id in generator_order]

    required = (length(bus_ids), length(branch_keys))
    length(bus_angle_deg) == required[1] ||
        return CaseOutcome(case.spec.id, case.spec.label, case.spec.position,
            case.input_digest, :incomplete_measurements, "bus angle axis mismatch", nothing)
    length(branch_from) == required[2] && length(branch_to) == required[2] ||
        return CaseOutcome(case.spec.id, case.spec.label, case.spec.position,
            case.input_digest, :incomplete_measurements, "branch terminal axis mismatch", nothing)
    all(isfinite, values(bus_angle_deg)) && all(isfinite, values(bus_injections)) ||
        return CaseOutcome(case.spec.id, case.spec.label, case.spec.position,
            case.input_digest, :incomplete_measurements, "non-finite bus measurements", nothing)
    all(isfinite, values(branch_from)) && all(isfinite, values(branch_to)) ||
        return CaseOutcome(case.spec.id, case.spec.label, case.spec.position,
            case.input_digest, :incomplete_measurements, "non-finite branch measurements", nothing)

    payload = (
        bus_order = bus_ids,
        bus_voltage_angle_degrees = [bus_angle_deg[id] for id in bus_ids],
        bus_active_injection_mw = [bus_injections[id] for id in bus_ids],
        branch_order = branch_order,
        branch_from_active_flow_mw = [branch_from[id] for id in branch_order],
        branch_to_active_flow_mw = [branch_to[id] for id in branch_order],
        generator_order = generator_order,
        generator_active_power_mw = generator_active_power,
        input_network_digest = case.input_digest,
        solver = "PowerModels.jl",
        termination = termination,
    )

    return CaseOutcome(case.spec.id, case.spec.label, case.spec.position,
        case.input_digest, :solved, "", payload)
end

function canonicalize_outcomes(specs::Vector{CaseSpec}, outcomes::Vector{CaseOutcome},
                               prepared::Dict{String,PreparedCase})
    expected = [spec.id for spec in specs]
    length(unique(expected)) == length(expected) || error("duplicate requested case ID")
    by_id = Dict{String,CaseOutcome}()
    for outcome in outcomes
        outcome.case_id in expected || error("unknown result case ID $(outcome.case_id)")
        haskey(by_id, outcome.case_id) && error("duplicate result case ID $(outcome.case_id)")
        if haskey(prepared, outcome.case_id)
            outcome.input_digest == prepared[outcome.case_id].input_digest ||
                error("result/input digest mismatch for $(outcome.case_id)")
        else
            outcome.status == :preparation_failed ||
                error("a case without a prepared input must be a preparation failure")
            outcome.input_digest === nothing ||
                error("preparation failure unexpectedly carries an input digest")
        end
        by_id[outcome.case_id] = outcome
    end
    Set(keys(by_id)) == Set(expected) || error("missing contingency outcomes")
    return [by_id[id] for id in expected]
end

function main()
    base_module = parse(CASE_PATH)
    base_ir = serialize(base_module).text
    base_digest = bytes2hex(sha256(base_ir))

    # Same human label is intentional. Stable IDs and original positions are
    # the real row identity; labels are descriptive only.
    specs = [
        CaseSpec("n1-line-4-5", "same", 1, "4-5"),
        CaseSpec("n1-line-7-8", "same", 2, "7-8"),
        CaseSpec("invalid-branch-control", "same", 3, "not-a-real-branch"),
    ]

    prepared = Dict{String,PreparedCase}()
    outcomes = CaseOutcome[]
    for spec in specs
        try
            prepared[spec.id] = prepare_case(base_ir, spec)
        catch error
            push!(outcomes, CaseOutcome(spec.id, spec.label, spec.position,
                nothing, :preparation_failed, sprint(showerror, error), nothing))
        end
    end

    # Prepare/solve successes independently. One bad sibling must not abort
    # the remaining batch.
    replies = CaseOutcome[]
    for spec in specs
        haskey(prepared, spec.id) || continue
        push!(replies, solve_powermodels(prepared[spec.id]))
    end

    # Simulate asynchronous completion or transport that returns cases in
    # reverse order. The consumer must restore the requested order by ID.
    append!(outcomes, reverse(replies))
    report = canonicalize_outcomes(specs, outcomes, prepared)

    @test base_digest == bytes2hex(sha256(serialize(base_module).text))
    @test length(report) == length(specs)
    @test report[1].label == report[2].label
    @test report[1].case_id != report[2].case_id
    @test report[1].status == :solved
    @test report[2].status == :solved
    @test report[3].status == :preparation_failed
    @test report[1].position < report[2].position < report[3].position

    # A payload from case 1 cannot be attached to case 2 just by changing its
    # label or array position: the expected input digest remains different.
    swapped = deepcopy(report)
    wrong = swapped[1]
    swapped[1] = CaseOutcome(specs[2].id, wrong.label, specs[2].position,
        wrong.input_digest, wrong.status, wrong.detail, wrong.payload)
    @test_throws ErrorException canonicalize_outcomes(specs, swapped, prepared)

    # Exact coverage is mandatory. Duplicate, missing, and unknown IDs fail.
    @test_throws ErrorException canonicalize_outcomes(specs, report[1:end-1], prepared)
    duplicate = [report[1], report[1], report[3]]
    @test_throws ErrorException canonicalize_outcomes(specs, duplicate, prepared)
    unknown = [report[1], report[2],
        CaseOutcome("foreign", "x", 4, nothing, :preparation_failed, "", nothing)]
    @test_throws ErrorException canonicalize_outcomes(specs, unknown, prepared)

    println("GridFM/PowerModels.jl DC contingency consumer spike")
    for outcome in report
        println("  ", outcome.position, " ", outcome.case_id, " [", outcome.status, "]")
        if outcome.payload !== nothing
            println("    buses=", length(outcome.payload.bus_order),
                    " branches=", length(outcome.payload.branch_order),
                    " input_sha256=", outcome.input_digest)
        else
            println("    ", outcome.detail)
        end
    end
    println("  base input unchanged; duplicate labels, reversed delivery, input digest,")
    println("  missing/duplicate/unknown result controls passed.")
end

main()
