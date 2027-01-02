module PackageScanner

# Core dependencies
using RCall
using Dates
using Infiltrator
using CSV
using DataFrames
using JSON
using MAT
using Pickle
import Parquet2
using PyCall
using Statistics
using ZipFile

# Additional dependencies from JPEtools
using Glob
using Printf
using SHA
using TestItems
using TOML

# Harness-neutral LLM stage prototype (additive; no production caller changes)
include("stage_schema.jl")
include("stage_api.jl")
include("omp_backend.jl")

# PII Scanning modules
include("constants.jl")
include("data-loading.jl")
include("data_plausibility.jl")
include("detection.jl")
include("CodeQualityScanner.jl")
include("secrets_scan.jl")
include("llm_usage_scan.jl")
include("reporting.jl")

# Package Analysis modules
include("file_classification.jl")
include("path_analysis.jl")
include("file_metadata.jl")
include("readme_parser.jl")
include("data_dependency_audit.jl")
include("rng_construction.jl")
include("latex_extraction.jl")
include("claims_extraction.jl")
include("crosscheck.jl")
include("provenance.jl")
include("stage_prototypes.jl")
include("precheck.jl")
include("zip.jl")
include("runner_update.jl")

end # module
