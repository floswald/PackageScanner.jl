# JSON Schema validation for the harness-neutral stage boundary.
#
# This is intentionally a small, fail-closed validator for the JSON Schema
# features used by the JPE stage schemas. Unsupported assertion keywords are
# errors, never silently ignored. Annotation-only keywords are ignored.

struct StageSchemaError <: Exception
    path::String
    message::String
end

function Base.showerror(io::IO, err::StageSchemaError)
    print(io, err.message)
end

const _SCHEMA_ANNOTATION_KEYS = Set([
    "\$schema", "\$id", "\$comment", "title", "description", "default",
    "examples", "deprecated", "readOnly", "writeOnly",
])
const _SCHEMA_SUPPORTED_KEYS = Set([
    "type", "enum", "properties", "required", "additionalProperties", "items",
    "minItems", "maxItems", "uniqueItems", "minLength", "maxLength", "pattern",
    "minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum",
])

_is_json_null(value) = value === nothing || ismissing(value)
_is_json_integer(value) = value isa Integer && !(value isa Bool)
_is_json_number(value) = value isa Real && !(value isa Bool)

function _schema_type_matches(value, type_name::AbstractString)
    type_name == "object" && return value isa AbstractDict
    type_name == "array" && return value isa AbstractVector
    type_name == "string" && return value isa AbstractString
    type_name == "integer" && return _is_json_integer(value)
    type_name == "number" && return _is_json_number(value)
    type_name == "boolean" && return value isa Bool
    type_name == "null" && return _is_json_null(value)
    return false
end

function _schema_type_matches(value, type_names::AbstractVector)
    return any(type_name -> type_name isa AbstractString && _schema_type_matches(value, type_name), type_names)
end

function _schema_errors(value, schema, path::String)
    schema isa AbstractDict || return ["$path: schema must be an object"]
    errors = String[]

    for key in keys(schema)
        key_string = String(key)
        if !(key_string in _SCHEMA_SUPPORTED_KEYS) && !(key_string in _SCHEMA_ANNOTATION_KEYS)
            push!(errors, "$path: unsupported schema keyword `$key_string`")
        end
    end
    isempty(errors) || return errors

    if haskey(schema, "type")
        type_spec = schema["type"]
        valid_type = type_spec isa AbstractString || type_spec isa AbstractVector ?
            _schema_type_matches(value, type_spec) : false
        if !valid_type
            push!(errors, "$path: value does not match schema type $(JSON.json(type_spec))")
            return errors
        end
    end

    if haskey(schema, "enum")
        choices = schema["enum"]
        if !(choices isa AbstractVector)
            push!(errors, "$path: enum must be an array")
        elseif !any(choice -> isequal(value, choice), choices)
            push!(errors, "$path: value is not in the schema enum")
        end
    end

    if value isa AbstractDict
        properties = get(schema, "properties", Dict{String,Any}())
        properties_valid = properties isa AbstractDict
        if !properties_valid
            push!(errors, "$path: properties must be an object")
            properties = Dict{String,Any}()
        end

        required = get(schema, "required", Any[])
        if !(required isa AbstractVector)
            push!(errors, "$path: required must be an array")
        else
            for key in required
                if !(key isa AbstractString)
                    push!(errors, "$path: required keys must be strings")
                elseif !haskey(value, key)
                    push!(errors, "$path: missing required property `$key`")
                end
            end
        end

        for (key, subschema) in properties
            if haskey(value, key)
                append!(errors, _schema_errors(value[key], subschema, "$path.$key"))
            end
        end

        additional = get(schema, "additionalProperties", true)
        for key in keys(value)
            haskey(properties, key) && continue
            if additional === false
                push!(errors, "$path: additional property `$key` is not allowed")
            elseif additional isa AbstractDict
                append!(errors, _schema_errors(value[key], additional, "$path.$key"))
            elseif additional !== true
                push!(errors, "$path: additionalProperties must be boolean or an object")
            end
        end
    end

    if value isa AbstractVector
        if haskey(schema, "items")
            items = schema["items"]
            if items isa AbstractDict
                for (index, item) in enumerate(value)
                    append!(errors, _schema_errors(item, items, "$path[$index]"))
                end
            else
                push!(errors, "$path: items must be an object in this prototype")
            end
        end

        for (keyword, comparison) in (("minItems", <), ("maxItems", >))
            haskey(schema, keyword) || continue
            limit = schema[keyword]
            if !_is_json_integer(limit) || limit < 0
                push!(errors, "$path: $keyword must be a non-negative integer")
            elseif comparison(length(value), limit)
                push!(errors, "$path: array length violates $keyword")
            end
        end

        if get(schema, "uniqueItems", false) === true
            for i in eachindex(value), j in (i + 1):length(value)
                if isequal(value[i], value[j])
                    push!(errors, "$path: array items are not unique")
                    break
                end
            end
        elseif haskey(schema, "uniqueItems") && !(schema["uniqueItems"] isa Bool)
            push!(errors, "$path: uniqueItems must be boolean")
        end
    end

    if value isa AbstractString
        for (keyword, comparison) in (("minLength", <), ("maxLength", >))
            haskey(schema, keyword) || continue
            limit = schema[keyword]
            if !_is_json_integer(limit) || limit < 0
                push!(errors, "$path: $keyword must be a non-negative integer")
            elseif comparison(length(value), limit)
                push!(errors, "$path: string length violates $keyword")
            end
        end
        if haskey(schema, "pattern")
            pattern = schema["pattern"]
            if !(pattern isa AbstractString)
                push!(errors, "$path: pattern must be a string")
            else
                try
                    occursin(Regex(pattern), value) || push!(errors, "$path: string does not match pattern")
                catch
                    push!(errors, "$path: invalid schema regex")
                end
            end
        end
    end

    if _is_json_number(value)
        for (keyword, comparison) in (
            ("minimum", <), ("maximum", >),
            ("exclusiveMinimum", <=), ("exclusiveMaximum", >=),
        )
            haskey(schema, keyword) || continue
            limit = schema[keyword]
            if !_is_json_number(limit)
                push!(errors, "$path: $keyword must be numeric")
            elseif comparison(value, limit)
                push!(errors, "$path: numeric value violates $keyword")
            end
        end
    end

    return errors
end

"""
    validate_stage_data(data, schema)

Validate `data` against the supported JSON Schema subset. Returns `nothing`
on success and throws `StageSchemaError` on the first validation report.
Unsupported assertion keywords fail closed rather than being ignored.
"""
function validate_stage_data(data, schema::AbstractDict)
    errors = _schema_errors(data, schema, "\$")
    if !isempty(errors)
        n = min(10, length(errors))
        throw(StageSchemaError("\$", join(errors[1:n], "; ")))
    end
    return nothing
end
