"""
    read_parquet(filepath::String; max_rows = nothing) -> Union{DataFrame,Nothing}

Read a `.parquet` file into a `DataFrame`, keeping at most `max_rows` rows
(all rows when `nothing`). Returns `nothing`, with a warning that gives the
reason, if no reader can open the file.

Tries Julia's `Parquet2` first, then R's `rio::import` (which uses
`nanoparquet`). The order matters: Brotli-compressed parquet files, which
some replication packages ship, cannot be read by `nanoparquet` ("Compression
is not supported yet") nor by the macOS CRAN build of R `arrow`, but
`Parquet2` reads them. `rio` stays as a fallback for the files `Parquet2`
cannot parse.
"""
function read_parquet(filepath::String; max_rows = nothing)
    errors = String[]
    data = try
        DataFrame(Parquet2.Dataset(filepath); copycols = true)
    catch e
        push!(errors, "Parquet2: " * first(sprint(showerror, e), 200))
        nothing
    end
    if data === nothing
        R"""
        pq_data <- tryCatch(rio::import($filepath),
                            error = function(e) conditionMessage(e))
        """
        rdata = try
            rcopy(R"pq_data")
        catch e
            "conversion: " * first(sprint(showerror, e), 200)
        end
        if rdata isa DataFrame
            data = rdata
        else
            push!(errors, "rio: " * first(string(rdata), 200))
        end
    end
    if data === nothing
        @warn "could not read parquet file $filepath: $(join(errors, "; "))"
        return nothing
    end
    return max_rows === nothing ? data : first(data, max_rows)
end

"""
    load_data_metadata(filepath::String, max_rows = 1000)

Load metadata from a data file.
For CSV files, uses Julia's CSV package; for `.parquet`, `read_parquet`.
For other file types, uses R's rio package.
Returns a dictionary with variable names, labels, and sample values,
or `nothing` if the file cannot be loaded.

# Arguments
- `filepath::String`: Path to the data file
- `max_rows::Int`: Maximum number of rows to read (default: 1000)

# Returns
- `Dict` with keys: `var_names`, `var_labels`, `samples`
- `nothing` if file cannot be loaded

# Examples
```julia
metadata = load_data_metadata("data/survey.dta")
println(metadata["var_names"])
```
"""
function load_data_metadata(filepath::String, max_rows = 1000)
    
    fname, ext = Base.Filesystem.splitext(filepath)
    ext = lowercase(ext)

    if ext == ".csv"
        # Read CSV with Julia's CSV package
        data = try
            CSV.read(filepath, limit = max_rows, DataFrame) 
        catch
            @warn "file $filepath does not exist"
            return nothing
        end
        
        # Extract metadata using Julia function
        return extract_metadata(data)

    elseif ext == ".parquet"
        data = read_parquet(filepath; max_rows = max_rows)
        return data === nothing ? nothing : extract_metadata(data)
    elseif ext == ".mat"
        data = matread(filepath)
        return extract_metadata(data)
    elseif (ext == ".pkl" || ext == ".pickle")
        data = try
            Pickle.load(filepath, proto = 5)
        catch e
            @warn "could not load pickle file $filepath: $e"
            return nothing
        end
        return extract_metadata(data)
    else
        # Use R only to read the data (no metadata extraction in R)
        R"""
        is_dta <- tools::file_ext($filepath) == "dta"

        # we only read the first 1000 rows of a stata file
        if (is_dta) {
            data = tryCatch(
                haven::read_dta($filepath, n_max = $max_rows),
                error = function(e){
                    message("Could not read file: ", $filepath)
                    return(NULL)
                }
            )
        } else {
            data <- tryCatch(
                rio::import($filepath),
                error = function(e) {
                    message("Could not read file: ", $filepath)
                    return(NULL)
                }
            )
        }
        # extract labels
        labs <- lapply(data, function(x){attr(x, "label")})
        """
            
        # Get the data from R
        # this only works for very simple conversions
        # basically rectangular data structures only
        labs = nothing
        try
            @rget data
            @rget labs
        catch
            @warn "conversion failed: $filepath"
            data = nothing
        end
        
        # Extract metadata using the same Julia function
        return extract_metadata(data, labels = labs)
    end
end

"""
    extract_metadata(data)

Extract metadata from a dataset, including variable names, labels, and sample values.
Works with DataFrames, Dicts, and other tabular objects.

# Arguments
- `data`: A dataset (DataFrame, Dict, CSV.File, etc.)
- `labels`: Optional variable labels

# Returns
- `Dict` with keys: `var_names`, `var_labels`, `samples`
"""
function extract_metadata(data; labels = nothing)
    if isnothing(data) || data isa Number
        return nothing
    end


    
    # Handle Dict separately
    if data isa AbstractDict
        var_names = collect(keys(data))
        
        # Get sample values for each key
        samples = Dict{String, Vector{String}}()
        for name in var_names
            val = data[name]
            
            # Handle different value types
            if val isa AbstractVector
                # Vector: treat like a column
                non_missing = filter(!ismissing, val)
                unique_vals = unique(non_missing)
                n_samples = min(5, length(unique_vals))
                if n_samples > 0
                    samples[String(name)] = map(x -> string(x), unique_vals[1:n_samples])
                else
                    samples[String(name)] = String[]
                end
            else
                # Scalar or other type: just convert to string
                samples[String(name)] = [string(val)]
            end
        end
        
        return Dict(
            "var_names" => map(String, var_names),
            "var_labels" => labels,
            "samples" => samples
        )
    elseif data isa AbstractDataFrame
        # Handle DataFrame-like objects (original logic)
        var_names = names(data)
        
        # Get sample values for each variable (up to 5 unique non-missing)
        samples = Dict{String, Vector{String}}()
        for name in var_names
            col = data[!, name]
            # Filter out missing values
            non_missing = filter(!ismissing, col)
            # Get unique values
            unique_vals = unique(non_missing)
            # Take up to 5 samples
            n_samples = min(5, length(unique_vals))
            if n_samples > 0
                # Convert to strings
                samples[String(name)] = map(x -> string(x), unique_vals[1:n_samples])
            else
                samples[String(name)] = String[]
            end
        end
        
        # Return as dictionary
        return Dict(
            "var_names" => map(String, var_names),
            "var_labels" => labels,
            "samples" => samples
        )
    else
        @warn "unsupported data type $(typeof(data)) for metadata extraction"
        return nothing
    end
end