using PowerIO
using PowerModels
using Test

const CASE9 = joinpath(@__DIR__, "..", "data", "case9.m")
const POWER_BASE_MVA = 100.0

struct ConsumerCase
    id::String
    label::String
    position::Int
    actions::Vector{ComponentId}
    input::PioModule
end

function branch_component(net, from_bus::Int, to_bus::Int)
    rows = filter(net.branches) do branch
        (branch.from_bus_id == from_bus && branch.to_bus_id == to_bus) ||
        (branch.from_bus_id == to_bus && branch.to_bus_id == from_bus)
    end
    length(rows) == 1 || error("expected one branch between buses $from_bus and $to_bus, found $(length(rows))")
    component_id = something(only(rows).component_id)
    return ComponentId("branch", component_id)
end

function fresh_dc_input(base_dc::PioModule)
    bytes = Vector{UInt8}(codeunits(serialize(base_dc).text))
    restored = deserialize(IOBuffer(bytes))
    restored isa PioModule{DcPfInstance} || error("DC input round-trip changed its calculation type")
    return restored
end

function branch_index_map(base_network::BalancedNetwork, pm_data)
    pm_rows_by_index = Dict(Int(row["index"]) => (key, row) for (key, row) in pm_data["branch"])
    mapping = Dict{String,String}()
    for (row_index, branch) in enumerate(base_network.branches)
        id = something(branch.component_id)
        haskey(mapping, id) && error("duplicate PowerIO branch identity $id")
        haskey(pm_rows_by_index, row_index) || error("PowerModels omitted branch row $row_index")
        key, pm_branch = pm_rows_by_index[row_index]
        @test Int(pm_branch["f_bus"]) == branch.from_bus_id
        @test Int(pm_branch["t_bus"]) == branch.to_bus_id
        @test isapprox(pm_branch["br_r"], branch.resistance_pu; atol=1e-12, rtol=1e-12)
        @test isapprox(pm_branch["br_x"], branch.reactance_pu; atol=1e-12, rtol=1e-12)
        mapping[id] = key
    end
    @test length(mapping) == length(base_network.branches)
    @test length(pm_data["branch"]) == length(base_network.branches)
    return mapping
end

function mirror_prepared_status!(pm_data, case_network, pm_key_by_component)
    for branch in case_network.branches
        id = something(branch.component_id)
        key = get(pm_key_by_component, id, nothing)
        key === nothing && error("prepared case introduced an unknown branch identity $id")
        pm_branch = pm_data["branch"][key]
        pm_branch["br_status"] = branch.in_service ? 1 : 0
    end
    return pm_data
end

function connected_component_count(pm_data)
    buses = Set(Int(bus["index"]) for bus in values(pm_data["bus"]) if Int(bus["bus_type"]) != 4)
    adjacency = Dict(bus => Int[] for bus in buses)
    for branch in values(pm_data["branch"])
        Int(branch["br_status"]) == 0 && continue
        from_bus, to_bus = Int(branch["f_bus"]), Int(branch["t_bus"])
        from_bus in buses && to_bus in buses || continue
        push!(adjacency[from_bus], to_bus)
        push!(adjacency[to_bus], from_bus)
    end
    unseen = Set(buses)
    components = 0
    while !isempty(unseen)
        components += 1
        root = pop!(unseen)
        queue = [root]
        while !isempty(queue)
            current = pop!(queue)
            for neighbor in adjacency[current]
                if neighbor in unseen
                    delete!(unseen, neighbor)
                    push!(queue, neighbor)
                end
            end
        end
    end
    return components
end

function assemble_consumer_results(results, cases)
    requested = Dict(case.id => case for case in cases)
    length(results) == length(cases) ||
        throw(ArgumentError("result coverage does not match the requested cases"))
    seen = Set{String}()
    for result in results
        haskey(requested, result.id) ||
            throw(ArgumentError("unknown result identity $(result.id)"))
        result.id in seen && throw(ArgumentError("duplicate result identity $(result.id)"))
        result.input === requested[result.id].input ||
            throw(ArgumentError("result $(result.id) is associated with a different calculation input"))
        push!(seen, result.id)
    end
    length(seen) == length(requested) ||
        throw(ArgumentError("one or more requested results are missing"))
    return sort(results; by=result -> result.position)
end

function run_powermodels_case(case::ConsumerCase, base_pm_data, pm_key_by_component)
    pm_data = deepcopy(base_pm_data)
    mirror_prepared_status!(pm_data, case.input.value.network, pm_key_by_component)
    @test length(pm_data["branch"]) == length(base_pm_data["branch"])

    components = connected_component_count(pm_data)
    if components != 1
        return (
            id=case.id, label=case.label, position=case.position, input=case.input,
            outcome=:islanding, measurements=nothing, pm_data=pm_data,
        )
    end

    result = PowerModels.compute_dc_pf(pm_data)
    @test result["termination_status"] === true
    solved_data = deepcopy(pm_data)
    PowerModels.update_data!(solved_data, result["solution"])
    branch_flows = PowerModels.calc_branch_flow_dc(solved_data)
    bus_angles = Dict(
        Int(bus["index"]) => Float64(bus_solution["va"])
        for (key, bus_solution) in result["solution"]["bus"]
        for bus in (pm_data["bus"][key],)
    )
    measurements = (
        bus_angles_rad=bus_angles,
        branch_from_mw=Dict(
            key => Float64(flow["pf"]) * POWER_BASE_MVA
            for (key, flow) in branch_flows["branch"]
        ),
    )
    return (
        id=case.id, label=case.label, position=case.position, input=case.input,
        outcome=:converged, measurements=measurements, pm_data=pm_data,
    )
end

@testset "PowerModels.jl parallel DC-contingency consumer contract" begin
    @test isfile(CASE9)
    source = parse(CASE9)
    base_network = source.value
    base_dc = to_dc_pf_instance(source)
    @test base_dc isa PioModule{DcPfInstance}

    base_pm_data = to_powermodels(source)
    @test base_pm_data["per_unit"] === true
    @test base_pm_data["baseMVA"] == POWER_BASE_MVA
    pm_key_by_component = branch_index_map(base_network, base_pm_data)

    line_45 = branch_component(base_network, 4, 5)
    line_78 = branch_component(base_network, 7, 8)
    line_14 = branch_component(base_network, 1, 4)
    line_49 = branch_component(base_network, 4, 9)

    specifications = [
        (id="case-001", label="duplicate source name", position=1, actions=[line_45]),
        (id="case-002", label="duplicate source name", position=2, actions=[line_78]),
        (id="case-island", label="radial island control", position=3, actions=[line_14, line_45, line_49]),
        (id="case-unresolved", label="missing equipment control", position=4,
         actions=[ComponentId("branch", "missing-powerio-equipment")]),
    ]

    cases = ConsumerCase[]
    preparation_failures = Dict{String,String}()
    for specification in specifications
        input = fresh_dc_input(base_dc)
        if specification.id == "case-unresolved"
            before_status = [branch.in_service for branch in input.value.network.branches]
            error_record = try
                apply_updates!(input, [set_branch_in_service(only(specification.actions), false)])
                nothing
            catch err
                err
            end
            @test error_record isa PowerIOError
            @test error_record.code == "VALIDATE.UPDATE.COMPONENT_UNKNOWN"
            @test [branch.in_service for branch in input.value.network.branches] == before_status
            preparation_failures[specification.id] = error_record.code
            push!(cases, ConsumerCase(specification.id, specification.label,
                                      specification.position, specification.actions, input))
            continue
        end

        updates = [set_branch_in_service(id, false) for id in specification.actions]
        report = apply_updates!(input, updates)
        @test length(report) == length(specification.actions)
        @test report.connectivity_changed == (specification.id == "case-island")
        push!(cases, ConsumerCase(specification.id, specification.label,
                                  specification.position, specification.actions, input))
    end

    # The base input must remain intact after preparing independent copies.
    @test all(branch.in_service for branch in base_dc.value.network.branches)
    @test cases[1].input !== cases[2].input
    @test cases[1].input.value.network !== cases[2].input.value.network
    @test cases[1].label == cases[2].label
    @test cases[1].id != cases[2].id

    results = Any[]
    for case in cases
        if case.id == "case-unresolved"
            push!(results, (
                id=case.id, label=case.label, position=case.position, input=case.input,
                outcome=:unresolved, measurements=nothing, pm_data=nothing,
            ))
        else
            push!(results, run_powermodels_case(case, base_pm_data, pm_key_by_component))
        end
    end

    # Results intentionally arrive in reverse order; stable IDs and original
    # request positions, not duplicate labels or completion order, restore order.
    reverse!(results)
    registry = Dict(case.id => case for case in cases)
    @test length(registry) == length(specifications)
    ordered = assemble_consumer_results(results, cases)
    @test [result.id for result in ordered] == [spec.id for spec in specifications]
    @test ordered[1].label == ordered[2].label
    @test ordered[1].input === registry[ordered[1].id].input
    @test ordered[2].input === registry[ordered[2].id].input

    # A result for case-001 cannot be paired with case-002's input, even
    # though both cases have the same display label.
    swapped_input = merge(ordered[1], (input=registry["case-002"].input,))
    malformed_results = [swapped_input; ordered[2:end]]
    @test_throws ArgumentError assemble_consumer_results(malformed_results, cases)

    # The two connected, single-line outages produce complete outputs on the
    # original bus and branch axes. The outaged row is retained as NaN flow.
    expected_angles_deg = Dict(
        "case-001" => [0.0, 5.8793324347, -1.7884980755, -2.2111587230,
                      -13.8700209573, -4.6424008531, -4.3496054937, 0.0423248968,
                      -5.5193159219],
        "case-002" => [0.0, 21.1322455847, -6.6189475870, -2.2111587230,
                      -7.9349136793, -9.4728503633, -15.3287575507, 15.2952380468,
                      -0.3348904609],
    )
    expected_flows_mw = Dict(
        "case-001" => [67.0, NaN, -90.0, 85.0, -5.0, -105.0, -163.0, 58.0, -67.0],
        "case-002" => [67.0, 105.0, 15.0, 85.0, 100.0, NaN, -163.0, 163.0, 38.0],
    )
    for result in ordered[1:2]
        @test result.outcome == :converged
        @test length(result.measurements.bus_angles_rad) == length(base_network.buses)
        @test length(result.measurements.branch_from_mw) == length(base_network.branches)
        expected_angles = expected_angles_deg[result.id]
        for bus in base_network.buses
            actual_degrees = rad2deg(result.measurements.bus_angles_rad[bus.id])
            @test isapprox(actual_degrees, expected_angles[bus.id];
                           atol=1e-7, rtol=1e-9)
        end
        for (row, branch) in enumerate(base_network.branches)
            key = pm_key_by_component[something(branch.component_id)]
            actual = result.measurements.branch_from_mw[key]
            expected = expected_flows_mw[result.id][row]
            if isnan(expected)
                @test isnan(actual)
            else
                @test isapprox(actual, expected; atol=1e-7, rtol=1e-9)
            end
        end
    end

    @test ordered[3].outcome == :islanding
    @test connected_component_count(ordered[3].pm_data) > 1
    @test ordered[3].measurements === nothing
    @test ordered[4].outcome == :unresolved
    @test ordered[4].measurements === nothing
    @test preparation_failures["case-unresolved"] == "VALIDATE.UPDATE.COMPONENT_UNKNOWN"

    # Deliberately resolve case-001's outage to the other same-name row.
    # The stable-ID mapping must reject this swap as a different calculation.
    correct = ordered[1]
    wrong_pm_data = deepcopy(base_pm_data)
    correct_key = pm_key_by_component[line_45.local_id]
    swapped_key = pm_key_by_component[line_78.local_id]
    @test correct_key != swapped_key
    wrong_pm_data["branch"][swapped_key]["br_status"] = 0
    wrong_result = PowerModels.compute_dc_pf(wrong_pm_data)
    @test wrong_result["termination_status"] === true
    wrong_solution = deepcopy(wrong_pm_data)
    PowerModels.update_data!(wrong_solution, wrong_result["solution"])
    wrong_flows = PowerModels.calc_branch_flow_dc(wrong_solution)["branch"]
    finite_differences = Float64[]
    for (key, correct_mw) in correct.measurements.branch_from_mw
        wrong_pu = Float64(wrong_flows[key]["pf"])
        if isfinite(correct_mw) && isfinite(wrong_pu)
            push!(finite_differences, abs(correct_mw - wrong_pu * POWER_BASE_MVA))
        end
    end
    @test !isempty(finite_differences)
    @test maximum(finite_differences) > 1e-3
end
