# Additive prototype stage entry points. Production callers still use the
# existing run_claude_* functions until the backend contract is validated.

function _prototype_path(path::AbstractString, description::AbstractString; directory::Bool=false)
    resolved = abspath(String(path))
    valid = directory ? isdir(resolved) : isfile(resolved)
    valid || throw(ArgumentError("$description does not exist: $resolved"))
    return resolved
end

function _prototype_request(
    stage::Symbol,
    prompt::AbstractString,
    schema::AbstractDict,
    roots::Vector{String},
    tools::Vector{Symbol};
    thinking::Symbol,
    timeout_seconds::Real,
    max_cost_usd::Union{Real,Nothing},
    allow_auxiliary_models::Bool,
)
    return StageRequest(
        stage=stage,
        prompt=prompt,
        schema=schema,
        roots=roots,
        tools=tools,
        thinking=thinking,
        timeout_seconds=timeout_seconds,
        max_cost_usd=max_cost_usd,
        allow_auxiliary_models=allow_auxiliary_models,
    )
end

"""
    claims_stage_request(paper_text_path; thinking=:medium, ...)

Build the harness-neutral Stage C request. The paper remains a scoped read
root rather than being interpolated into the prompt as file contents.
"""
function claims_stage_request(
    paper_text_path::AbstractString;
    thinking::Symbol=:medium,
    timeout_seconds::Real=1200,
    max_cost_usd::Union{Real,Nothing}=nothing,
    allow_auxiliary_models::Bool=false,
)
    path = _prototype_path(paper_text_path, "paper text file")
    return _prototype_request(
        :claims_extraction,
        claims_extraction_prompt(path),
        JSON.parse(CLAIMS_JSON_SCHEMA),
        [dirname(path)],
        [:read];
        thinking=thinking,
        timeout_seconds=timeout_seconds,
        max_cost_usd=max_cost_usd,
        allow_auxiliary_models=allow_auxiliary_models,
    )
end

"""
    crosscheck_stage_request(bundle_dir; thinking=:medium, ...)

Build the Stage D request with the same read-only bundle scope as the existing
Claude wrapper.
"""
function crosscheck_stage_request(
    bundle_dir::AbstractString;
    thinking::Symbol=:medium,
    timeout_seconds::Real=1200,
    max_cost_usd::Union{Real,Nothing}=nothing,
    allow_auxiliary_models::Bool=false,
)
    path = _prototype_path(bundle_dir, "crosscheck bundle directory"; directory=true)
    return _prototype_request(
        :crosscheck,
        crosscheck_prompt(path),
        JSON.parse(CROSSCHECK_JSON_SCHEMA),
        [path],
        [:read];
        thinking=thinking,
        timeout_seconds=timeout_seconds,
        max_cost_usd=max_cost_usd,
        allow_auxiliary_models=allow_auxiliary_models,
    )
end

"""
    provenance_stage_request(bundle_dir, pkg_dir; thinking=:medium, ...)

Build the raw-data provenance request with read/glob/grep access to both the
supporting bundle and the complete replication package.
"""
function provenance_stage_request(
    bundle_dir::AbstractString,
    pkg_dir::AbstractString;
    thinking::Symbol=:medium,
    timeout_seconds::Real=1200,
    max_cost_usd::Union{Real,Nothing}=nothing,
    allow_auxiliary_models::Bool=false,
)
    bundle = _prototype_path(bundle_dir, "provenance bundle directory"; directory=true)
    pkg = _prototype_path(pkg_dir, "replication package directory"; directory=true)
    return _prototype_request(
        :provenance,
        provenance_prompt(bundle, pkg),
        JSON.parse(PROVENANCE_JSON_SCHEMA),
        [bundle, pkg],
        [:read, :glob, :grep];
        thinking=thinking,
        timeout_seconds=timeout_seconds,
        max_cost_usd=max_cost_usd,
        allow_auxiliary_models=allow_auxiliary_models,
    )
end

"""
    run_stage_claims(backend, paper_text_path; kwargs...)

Run the additive Stage C prototype through any conforming backend and return
`StageResult`. This does not replace `run_claude_claims_extraction`.
"""
function run_stage_claims(backend::AbstractStageBackend, paper_text_path::AbstractString; kwargs...)
    return execute_stage(backend, claims_stage_request(paper_text_path; kwargs...))
end

function _validate_claims_shape(claims)
    claims isa AbstractDict || throw(ArgumentError("crosscheck claims must be a JSON object"))
    for key in ("data_sources", "tables", "figures")
        if haskey(claims, key) && !(claims[key] isa AbstractVector)
            throw(ArgumentError("crosscheck claims field `$key` must be an array"))
        end
    end
    return nothing
end

function _claims_count(claims::AbstractDict)
    _validate_claims_shape(claims)
    return sum(length(get(claims, key, [])) for key in ("data_sources", "tables", "figures"))
end

function _check_crosscheck_result(result::StageResult, claims::AbstractDict)
    n_claims = _claims_count(claims)
    (n_claims == 0 || !isempty(get(result.data, "verdicts", []))) && return nothing
    throw(StageExecutionError(
        :invalid_output,
        result.metadata.harness,
        :crosscheck,
        "crosscheck returned no verdicts for $n_claims claims (attempts=$(result.metadata.attempts))",
    ))
end

"""
    run_stage_crosscheck(backend, bundle_dir; kwargs...)

Run Stage D through the common API and retain the existing empty-verdict guard.
Coverage calculation remains deterministic and outside the backend.
"""
function run_stage_crosscheck(backend::AbstractStageBackend, bundle_dir::AbstractString; kwargs...)
    path = _prototype_path(bundle_dir, "crosscheck bundle directory"; directory=true)
    claims_path = joinpath(path, "claims.json")
    isfile(claims_path) || throw(ArgumentError("crosscheck claims file does not exist: $claims_path"))
    claims = JSON.parse(read(claims_path, String))
    _validate_claims_shape(claims)
    result = execute_stage(backend, crosscheck_stage_request(path; kwargs...))
    _check_crosscheck_result(result, claims)
    return result
end

function _check_provenance_result(result::StageResult, n_roots::Integer)
    (n_roots == 0 || !isempty(get(result.data, "inputs", []))) && return nothing
    throw(StageExecutionError(
        :invalid_output,
        result.metadata.harness,
        :provenance,
        "provenance returned no inputs for $n_roots pipeline roots (attempts=$(result.metadata.attempts))",
    ))
end

function _validate_prototype_result(result::StageResult, request::StageRequest, backend::AbstractStageBackend)
    try
        _validate_stage_result(result, request, backend_metadata(backend))
    catch err
        err isa StageSchemaError && throw(StageExecutionError(
            :invalid_output,
            result.metadata.harness,
            request.stage,
            sprint(showerror, err),
        ))
        rethrow()
    end
    return result
end

"""
    run_stage_provenance(backend, pkg_dir, gen_dir; kwargs...)

Run provenance through the common API, retain the empty-input guard, and add
the deterministic RNG scan exactly as the existing Claude wrapper does. The
temporary supporting bundle is removed on every exit path.
"""
function run_stage_provenance(
    backend::AbstractStageBackend,
    pkg_dir::AbstractString,
    gen_dir::AbstractString;
    kwargs...,
)
    pkg = _prototype_path(pkg_dir, "replication package directory"; directory=true)
    gen = _prototype_path(gen_dir, "precheck output directory"; directory=true)
    bundle = mktempdir()
    try
        write_provenance_bundle(bundle, gen)
        request = provenance_stage_request(bundle, pkg; kwargs...)
        result = execute_stage(backend, request)
        n_roots = count_roots(read(joinpath(bundle, "data-lineage.md"), String))
        _check_provenance_result(result, n_roots)
        result.data["rng_in_construction"] = try
            scan_rng_construction(pkg)
        catch err
            @warn "random-number scan of construction code failed: $err"
            nothing
        end
        return _validate_prototype_result(result, request, backend)
    finally
        rm(bundle; recursive=true, force=true)
    end
end

"""
    run_omp_claims_extraction(backend::OmpBackend, paper_text_path; kwargs...)

Explicit omp prototype convenience wrapper. The backend is required so a
caller cannot accidentally inherit an interactive model or profile.
"""
function run_omp_claims_extraction(backend::OmpBackend, paper_text_path::AbstractString; kwargs...)
    return run_stage_claims(backend, paper_text_path; kwargs...)
end

function run_omp_crosscheck(backend::OmpBackend, bundle_dir::AbstractString; kwargs...)
    return run_stage_crosscheck(backend, bundle_dir; kwargs...)
end

function run_omp_provenance(backend::OmpBackend, pkg_dir::AbstractString, gen_dir::AbstractString; kwargs...)
    return run_stage_provenance(backend, pkg_dir, gen_dir; kwargs...)
end
