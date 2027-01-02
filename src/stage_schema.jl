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
const _SCHEMA_TYPES = Set(["object", "array", "string", "integer", "number", "boolean", "null"])

_is_json_null(value) = value === nothing || ismissing(value)
_is_json_integer(value) = value isa Integer && !(value isa Bool)
_is_json_number(value) = value isa Real && !(value isa Bool) && isfinite(value)

function _json_equal(left, right)
    if _is_json_null(left) || _is_json_null(right)
        return _is_json_null(left) && _is_json_null(right)
    elseif left isa Bool || right isa Bool
        return left === right
    elseif _is_json_number(left) && _is_json_number(right)
        return left == right
    elseif left isa AbstractDict && right isa AbstractDict
        length(left) == length(right) || return false
        return all(keys(left)) do key
            haskey(right, key) && _json_equal(left[key], right[key])
        end
    elseif left isa AbstractVector && right isa AbstractVector
        length(left) == length(right) || return false
        return all(i -> _json_equal(left[i], right[i]), eachindex(left))
    end
    return isequal(left, right)
end

# Validate the declaration tree independently of instance data. Otherwise an
# unsupported keyword below an absent property or an empty array is never seen.
function _schema_definition_errors(schema, path::String)
    schema isa AbstractDict || return ["$path: schema must be an object"]
    errors = String[]
    for key in keys(schema)
        if !(key isa AbstractString)
            push!(errors, "$path: schema keys must be strings")
            continue
        end
        key_string = String(key)
        if !(key_string in _SCHEMA_SUPPORTED_KEYS) && !(key_string in _SCHEMA_ANNOTATION_KEYS)
            push!(errors, "$path: unsupported schema keyword `$key_string`")
        end
    end
    isempty(errors) || return errors

    if haskey(schema, "type")
        type_spec = schema["type"]
        valid_type = if type_spec isa AbstractString
            type_spec in _SCHEMA_TYPES
        elseif type_spec isa AbstractVector
            !isempty(type_spec) &&
                all(name -> name isa AbstractString && name in _SCHEMA_TYPES, type_spec) &&
                length(unique(type_spec)) == length(type_spec)
        else
            false
        end
        valid_type || push!(errors, "$path: invalid schema type declaration")
    end

    if haskey(schema, "enum")
        choices = schema["enum"]
        if !(choices isa AbstractVector) || isempty(choices)
            push!(errors, "$path: enum must be a non-empty array")
        end
    end

    if haskey(schema, "properties")
        properties = schema["properties"]
        if !(properties isa AbstractDict)
            push!(errors, "$path: properties must be an object")
        else
            for (key, subschema) in properties
                key isa AbstractString || push!(errors, "$path: property names must be strings")
                append!(errors, _schema_definition_errors(subschema, "$path.properties.$key"))
            end
        end
    end

    if haskey(schema, "required")
        required = schema["required"]
        if !(required isa AbstractVector)
            push!(errors, "$path: required must be an array")
        elseif !all(key -> key isa AbstractString, required)
            push!(errors, "$path: required keys must be strings")
        elseif length(unique(required)) != length(required)
            push!(errors, "$path: required keys must be unique")
        end
    end

    if haskey(schema, "additionalProperties")
        additional = schema["additionalProperties"]
        if additional isa AbstractDict
            append!(errors, _schema_definition_errors(additional, "$path.additionalProperties"))
        elseif !(additional isa Bool)
            push!(errors, "$path: additionalProperties must be boolean or an object")
        end
    end

    if haskey(schema, "items")
        items = schema["items"]
        if items isa AbstractDict
            append!(errors, _schema_definition_errors(items, "$path.items"))
        else
            push!(errors, "$path: items must be an object in this prototype")
        end
    end

    for keyword in ("minItems", "maxItems", "minLength", "maxLength")
        haskey(schema, keyword) || continue
        limit = schema[keyword]
        if !_is_json_integer(limit) || limit < 0
            push!(errors, "$path: $keyword must be a non-negative integer")
        end
    end

    if haskey(schema, "uniqueItems") && !(schema["uniqueItems"] isa Bool)
        push!(errors, "$path: uniqueItems must be boolean")
    end

    if haskey(schema, "pattern")
        pattern = schema["pattern"]
        if !(pattern isa AbstractString)
            push!(errors, "$path: pattern must be a string")
        else
            try
                Regex(pattern)
            catch
                push!(errors, "$path: invalid schema regex")
            end
        end
    end

    for keyword in ("minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum")
        haskey(schema, keyword) || continue
        _is_json_number(schema[keyword]) || push!(errors, "$path: $keyword must be a finite number")
    end
    return errors
end

"""
    validate_stage_schema(schema)

Validate every declaration in the supported schema subset, including branches
that instance data might not reach. Throws `StageSchemaError` on invalid input.
"""
function validate_stage_schema(schema::AbstractDict)
    errors = _schema_definition_errors(schema, "\$")
    if !isempty(errors)
        n = min(10, length(errors))
        throw(StageSchemaError("\$", join(errors[1:n], "; ")))
    end
    return nothing
end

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
    if value isa Real && !(value isa Bool) && !_is_json_number(value)
        push!(errors, "$path: non-finite numbers are not valid JSON")
        return errors
    end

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
        elseif !any(choice -> _json_equal(value, choice), choices)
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
                # The key came from backend data, not from the trusted schema;
                # do not echo it into an exception where it could be a secret.
                push!(errors, "$path: additional property is not allowed")
            elseif additional isa AbstractDict
                # Keep untrusted instance keys out of nested error paths too.
                append!(errors, _schema_errors(value[key], additional, "$path.<additionalProperties>"))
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
                if _json_equal(value[i], value[j])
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
    validate_stage_schema(schema)
    errors = _schema_errors(data, schema, "\$")
    if !isempty(errors)
        n = min(10, length(errors))
        throw(StageSchemaError("\$", join(errors[1:n], "; ")))
    end
    return nothing
end
