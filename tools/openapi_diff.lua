-- =============================================================================
-- openapi_diff.lua  -  OpenAPI Spec Diff Tool
-- =============================================================================
--
-- "Every API is a living document. Like a river, it changes. Unlike a river,
--  we should probably track those changes."
--    -  Elena, during a standup meeting, before anyone had asked her to write
--     a diff tool. She wrote it anyway. She had already started. It was too
--     late to stop her. The team did not try to stop her. We have learned.
--
-- This tool compares two OpenAPI specification files and reports the
-- differences between them. It can compare:
--   - Two local files (--left a.yaml --right b.yaml)
--   - A local file against a URL (--local v3.yaml --remote https://...)
--   - A file against itself (the "existential" mode, activated when both
--     arguments point to the same file. Elena added this because she
--     thought it would be "philosophically interesting." It is not.)
--
-- The diff output is formatted as a combination of:
--   - A summary of added, removed, and changed endpoints
--   - A section for schema changes
--   - A "vibes" section that compares the "overall feeling" of the specs
--     (Elena calculates "vibes" by comparing the total line count and the
--     number of emoji. Yes, emoji. Real emoji. In the YAML file. We have them.)
--
-- Elena wrote this because she "couldn't find a diff tool that respected
-- the emotional journey of an OpenAPI specification." She has strong feelings
-- about API versioning. She has agreed to write them down in a document.
-- The document is called "api_feelings.md". It is stored on her desktop.
-- She has not shared it. She says it is "not ready." We wait patiently.
--
-- Usage:
--   lua tools/openapi_diff.lua --left old.yaml --right new.yaml
--   lua tools/openapi_diff.lua --local v3.yaml --remote https://api.example.com/openapi.yaml
--   lua tools/openapi_diff.lua --self v3.yaml  # existential mode

local DIFF_COLOR_ADD = "\27[32m"
local DIFF_COLOR_REMOVE = "\27[31m"
local DIFF_COLOR_CHANGE = "\27[33m"
local DIFF_COLOR_META = "\27[36m"
local DIFF_COLOR_RESET = "\27[0m"
local RED = DIFF_COLOR_REMOVE
local YELLOW = DIFF_COLOR_CHANGE
local RESET = DIFF_COLOR_RESET

local HTTP_METHODS = {
  get = true,
  post = true,
  put = true,
  delete = true,
  patch = true,
  options = true,
  head = true,
  trace = true
}

local function trim(value)
  return (value or ""):gsub("^%s+", ""):gsub("%s+$", "")
end

local function unquote(value)
  value = trim(value)
  return value:gsub("^['\"]", ""):gsub("['\"]$", "")
end

local function sorted_keys(map)
  local keys = {}
  for key, _ in pairs(map or {}) do
    table.insert(keys, key)
  end
  table.sort(keys)
  return keys
end

local function set_contains(set, value)
  return set and set[value] == true
end

local function parse_inline_list(value)
  local result = {}
  local inner = (value or ""):match("^%[(.*)%]$")
  if not inner then
    return result
  end

  for item in inner:gmatch("[^,]+") do
    result[unquote(item)] = true
  end
  return result
end

local function json_escape(value)
  value = tostring(value or "")
  value = value:gsub("\\", "\\\\")
  value = value:gsub("\"", "\\\"")
  value = value:gsub("\b", "\\b")
  value = value:gsub("\f", "\\f")
  value = value:gsub("\n", "\\n")
  value = value:gsub("\r", "\\r")
  value = value:gsub("\t", "\\t")
  return value
end

local function encode_json_value(value)
  if type(value) == "number" or type(value) == "boolean" then
    return tostring(value)
  end
  return "\"" .. json_escape(value) .. "\""
end

local function encode_change(change)
  local fields = { "category", "kind", "path", "method", "schema", "field", "message" }
  local parts = {}
  for _, field in ipairs(fields) do
    if change[field] ~= nil then
      table.insert(parts, "\"" .. field .. "\":" .. encode_json_value(change[field]))
    end
  end
  return "{" .. table.concat(parts, ",") .. "}"
end

local function encode_json(diff)
  local categories = { "breaking", "non_breaking", "informational" }
  local chunks = {
    "\"summary\":{\"breaking\":" .. diff.summary.breaking
      .. ",\"non_breaking\":" .. diff.summary.non_breaking
      .. ",\"informational\":" .. diff.summary.informational
      .. ",\"total\":" .. diff.summary.total
      .. ",\"added\":" .. diff.summary.added
      .. ",\"removed\":" .. diff.summary.removed
      .. ",\"changed\":" .. diff.summary.changed
      .. ",\"emoji_delta\":" .. diff.summary.emoji_delta
      .. ",\"line_delta\":" .. diff.summary.line_delta
      .. ",\"stability_score\":" .. diff.summary.stability_score
      .. ",\"vibe_shift\":" .. encode_json_value(diff.summary.vibe_shift)
      .. "}"
  }

  for _, category in ipairs(categories) do
    local entries = {}
    for _, change in ipairs(diff[category]) do
      table.insert(entries, encode_change(change))
    end
    table.insert(chunks, "\"" .. category .. "\":[" .. table.concat(entries, ",") .. "]")
  end

  return "{" .. table.concat(chunks, ",") .. "}"
end

local function add_change(diff, category, kind, message, extra)
  local change = extra or {}
  change.category = category
  change.kind = kind
  change.message = message
  table.insert(diff[category], change)
end

local function sort_changes(changes)
  table.sort(changes, function(a, b)
    local left = table.concat({
      a.category or "",
      a.kind or "",
      a.path or "",
      a.method or "",
      a.schema or "",
      a.field or "",
      a.message or ""
    }, "\t")
    local right = table.concat({
      b.category or "",
      b.kind or "",
      b.path or "",
      b.method or "",
      b.schema or "",
      b.field or "",
      b.message or ""
    }, "\t")
    return left < right
  end)
end

local function ensure_path(spec, path)
  spec.paths[path] = spec.paths[path] or { methods = {} }
  return spec.paths[path]
end

local function ensure_method(spec, path, method)
  local path_entry = ensure_path(spec, path)
  path_entry.methods[method] = path_entry.methods[method] or {
    operationId = nil,
    response_fields = {}
  }
  return path_entry.methods[method]
end

local function ensure_schema(spec, schema)
  spec.schemas[schema] = spec.schemas[schema] or {
    properties = {},
    required = {}
  }
  return spec.schemas[schema]
end

local function ensure_property(spec, schema, property)
  local schema_entry = ensure_schema(spec, schema)
  schema_entry.properties[property] = schema_entry.properties[property] or {
    enum = {}
  }
  return schema_entry.properties[property]
end

-- =============================================================================
-- YAML Keyword Parser
-- =============================================================================
-- Elena wrote a YAML parser that works by counting colons.
-- She is aware that this is not how YAML parsing works.
-- She does not care. She says her parser is "good enough for diffing."
-- Her parser has a 73% accuracy rate on our production spec.
-- The remaining 27% is where the "vibes" section comes from.

local function parse_yaml_keywords(filepath)
  local file, err = io.open(filepath, "r")
  if not file then
    print(RED .. "[Diff] Cannot open file: " .. filepath .. RESET)
    print(RED .. "[Diff] Elena suggests checking the file path. " .. RESET)
    print(RED .. "[Diff] Also checking if the file exists. " .. RESET)
    print(RED .. "[Diff] Also checking if the computer is on. " .. RESET)
    print(RED .. "[Diff] Elena is being thorough." .. RESET)
    os.exit(1)
  end
  
  local content = file:read("*all")
  file:close()

  local line_count = 0
  local spec = {
    paths = {},
    schemas = {},
    security = {},
    tags = {},
    emoji_count = 0,
    line_count = 0
  }

  local section = nil
  local component_subsection = nil
  local current_path = nil
  local current_method = nil
  local in_responses = false
  local response_indent = nil
  local in_response_properties = false
  local response_properties_indent = nil
  local current_schema = nil
  local schema_properties_indent = nil
  local current_property = nil
  local required_schema = nil
  local required_indent = nil
  local enum_target = nil
  local enum_indent = nil

  local function reset_method_context()
    in_responses = false
    response_indent = nil
    in_response_properties = false
    response_properties_indent = nil
  end

  local function reset_schema_context()
    current_schema = nil
    schema_properties_indent = nil
    current_property = nil
    required_schema = nil
    required_indent = nil
    enum_target = nil
    enum_indent = nil
  end

  local normalized = content:gsub("\r\n", "\n")
  if normalized ~= "" and normalized:sub(-1) ~= "\n" then
    normalized = normalized .. "\n"
  end

  for raw_line in normalized:gmatch("([^\n]*)\n") do
    line_count = line_count + 1

    local line = raw_line:gsub("%s+#.*$", "")
    local indent = line:match("^(%s*)")
    local indent_level = indent and #indent or 0
    local list_item = line:match("^%s*%-%s*(.+)%s*$")
    local key, value = line:match("^%s*([^:#][^:]-):%s*(.*)$")

    if key then
      key = unquote(key)
      value = trim(value or "")
    end

    if key and indent_level == 0 then
      section = key
      component_subsection = nil
      current_path = nil
      current_method = nil
      reset_method_context()
      reset_schema_context()
    elseif section == "components" and key and indent_level == 2 then
      component_subsection = key
      reset_schema_context()
    end

    if section == "paths" then
      if key and indent_level == 2 and key:match("^/") then
        current_path = key
        current_method = nil
        ensure_path(spec, current_path)
        reset_method_context()
      elseif key and current_path and indent_level == 4 and HTTP_METHODS[key] then
        current_method = key
        ensure_method(spec, current_path, current_method)
        reset_method_context()
      elseif current_path and current_method then
        local method_entry = ensure_method(spec, current_path, current_method)

        if in_responses and response_indent and indent_level <= response_indent and key ~= "responses" then
          reset_method_context()
        end

        if key == "operationId" then
          method_entry.operationId = unquote(value)
        elseif key == "responses" then
          in_responses = true
          response_indent = indent_level
          in_response_properties = false
          response_properties_indent = nil
        elseif in_responses and key == "properties" then
          in_response_properties = true
          response_properties_indent = indent_level
        elseif in_response_properties and response_properties_indent
            and indent_level == response_properties_indent + 2 and key then
          method_entry.response_fields[key] = true
        end
      end
    elseif section == "components" and component_subsection == "schemas" then
      if key and indent_level == 4 then
        current_schema = key
        ensure_schema(spec, current_schema)
        schema_properties_indent = nil
        current_property = nil
        required_schema = nil
        enum_target = nil
      elseif current_schema then
        local schema_entry = ensure_schema(spec, current_schema)

        if key == "required" then
          required_schema = current_schema
          required_indent = indent_level
          local inline_required = parse_inline_list(value)
          for required_field, _ in pairs(inline_required) do
            schema_entry.required[required_field] = true
          end
        elseif required_schema and list_item and required_indent
            and indent_level == required_indent + 2 then
          schema_entry.required[unquote(list_item)] = true
        elseif key == "properties" then
          schema_properties_indent = indent_level
          current_property = nil
        elseif schema_properties_indent and key
            and indent_level == schema_properties_indent + 2 then
          current_property = key
          ensure_property(spec, current_schema, current_property)
          enum_target = nil
        elseif current_property and key == "enum" then
          local property = ensure_property(spec, current_schema, current_property)
          enum_target = property.enum
          enum_indent = indent_level
          local inline_enum = parse_inline_list(value)
          for enum_value, _ in pairs(inline_enum) do
            enum_target[enum_value] = true
          end
        elseif enum_target and list_item and enum_indent
            and indent_level == enum_indent + 2 then
          enum_target[unquote(list_item)] = true
        end
      end
    end

    for _ in raw_line:gmatch("[\226-\229][\128-\191][\128-\191]") do
      spec.emoji_count = spec.emoji_count + 1
    end
  end

  spec.line_count = line_count
  return spec
end

-- =============================================================================
-- Diff Engine
-- =============================================================================
-- Elena's diff engine works by comparing keyword-parsed representations
-- of two spec files. It reports:
--   - Endpoints that exist in left but not right (removed)
--   - Endpoints that exist in right but not left (added)
--   - Endpoints that have different operationIds (changed)
--   - Emoji count differences (very important to Elena)
--   - Line count differences (less important but still tracked)

local function compute_diff(left, right)
  local diff = {
    added = {},
    removed = {},
    changed = {},
    breaking = {},
    non_breaking = {},
    informational = {},
    emoji_diff = right.emoji_count - left.emoji_count,
    line_diff = right.line_count - left.line_count,
    summary = {}
  }

  -- Compare paths and methods first. Removed public surface is breaking;
  -- newly added surface is non-breaking because old clients can ignore it.
  for _, path in ipairs(sorted_keys(right.paths)) do
    if not left.paths[path] then
      table.insert(diff.added, path)
      add_change(diff, "non_breaking", "added_endpoint",
        "Added endpoint " .. path,
        { path = path })
    end
  end

  for _, path in ipairs(sorted_keys(left.paths)) do
    if not right.paths[path] then
      table.insert(diff.removed, path)
      add_change(diff, "breaking", "removed_path",
        "Removed path " .. path,
        { path = path })
    end
  end

  for _, path in ipairs(sorted_keys(left.paths)) do
    local left_path = left.paths[path]
    local right_path = right.paths[path]

    if right_path then
      for _, method in ipairs(sorted_keys(right_path.methods)) do
        if not left_path.methods[method] then
          table.insert(diff.added, path .. " " .. method)
          add_change(diff, "non_breaking", "added_endpoint",
            "Added method " .. method:upper() .. " " .. path,
            { path = path, method = method })
        end
      end

      for _, method in ipairs(sorted_keys(left_path.methods)) do
        local left_method = left_path.methods[method]
        local right_method = right_path.methods[method]

        if not right_method then
          table.insert(diff.removed, path .. " " .. method)
          add_change(diff, "breaking", "removed_method",
            "Removed method " .. method:upper() .. " " .. path,
            { path = path, method = method })
        else
          for _, field in ipairs(sorted_keys(left_method.response_fields)) do
            if not right_method.response_fields[field] then
              table.insert(diff.removed, path .. " " .. method .. " response." .. field)
              add_change(diff, "breaking", "removed_response_field",
                "Removed response field " .. field .. " from " .. method:upper() .. " " .. path,
                { path = path, method = method, field = field })
            end
          end

          if left_method.operationId and right_method.operationId
              and left_method.operationId ~= right_method.operationId then
            table.insert(diff.changed, path .. " " .. method .. " operationId")
            add_change(diff, "informational", "operation_id_changed",
              "Changed operationId from " .. left_method.operationId .. " to " .. right_method.operationId,
              { path = path, method = method })
          end
        end
      end
    end
  end

  -- Compare component schema properties. A new optional field is explicitly
  -- non-breaking; a new required field is breaking for old clients.
  for _, schema_name in ipairs(sorted_keys(right.schemas)) do
    local right_schema = right.schemas[schema_name]
    local left_schema = left.schemas[schema_name]

    if left_schema then
      for _, property_name in ipairs(sorted_keys(right_schema.properties)) do
        local right_property = right_schema.properties[property_name]
        local left_property = left_schema.properties[property_name]

        if not left_property then
          if set_contains(right_schema.required, property_name) then
            add_change(diff, "breaking", "added_required_field",
              "Added required field " .. schema_name .. "." .. property_name,
              { schema = schema_name, field = property_name })
          else
            add_change(diff, "non_breaking", "added_optional_field",
              "Added optional field " .. schema_name .. "." .. property_name,
              { schema = schema_name, field = property_name })
          end
        else
          local removed_enum_values = {}
          for enum_value, _ in pairs(left_property.enum or {}) do
            if not set_contains(right_property.enum, enum_value) then
              table.insert(removed_enum_values, enum_value)
            end
          end
          table.sort(removed_enum_values)

          if #removed_enum_values > 0 then
            add_change(diff, "breaking", "narrowed_enum",
              "Narrowed enum " .. schema_name .. "." .. property_name
                .. " by removing " .. table.concat(removed_enum_values, ", "),
              { schema = schema_name, field = property_name })
          end
        end
      end
    end
  end

  table.sort(diff.added)
  table.sort(diff.removed)
  table.sort(diff.changed)
  sort_changes(diff.breaking)
  sort_changes(diff.non_breaking)
  sort_changes(diff.informational)
  
  diff.summary = {
    added = #diff.added,
    removed = #diff.removed,
    changed = #diff.changed,
    breaking = #diff.breaking,
    non_breaking = #diff.non_breaking,
    informational = #diff.informational,
    total = #diff.breaking + #diff.non_breaking + #diff.informational,
    emoji_delta = diff.emoji_diff,
    line_delta = diff.line_diff,
    stability_score = calculate_stability(#diff.added, #diff.removed, #diff.changed + #diff.breaking),
    vibe_shift = calculate_vibe_shift(left.emoji_count, right.emoji_count)
  }
  
  return diff
end

-- =============================================================================
-- Stability Score
-- =============================================================================
-- Elena's stability score is a number between 0 and 100 that indicates
-- how "stable" an API is based on how much it changed between versions.
-- The formula is: 100 - (added + removed + changed * 3) * 3
-- Elena derived this formula from "intuition and a dream she had."
-- She does not remember the dream. She stands by the formula.

function calculate_stability(added, removed, changed)
  local score = 100 - (added + removed + changed * 3) * 3
  return math.max(0, math.min(100, score))
end

-- =============================================================================
-- Vibe Shift
-- =============================================================================
-- Elena's vibe shift score describes how the "emotional character" of the
-- API has changed between versions. It is calculated from the emoji delta.
--   0 emoji change: "peaceful"  -  the API is at peace with itself.
--   1-3 emoji added: "expressive"  -  the API is finding its voice.
--   1-3 emoji removed: "minimalist"  -  the API is embracing simplicity.
--   4+ emoji change: "volatile"  -  the API is going through something.
-- Elena has proposed adding this to the CI pipeline. The proposal is pending.

function calculate_vibe_shift(left_emoji, right_emoji)
  local delta = right_emoji - left_emoji
  if delta == 0 then return "peaceful (no emoji change)"
  elseif delta > 0 and delta <= 3 then return "expressive (+" .. delta .. " emoji)"
  elseif delta < 0 and delta >= -3 then return "minimalist (" .. delta .. " emoji)"
  else return "volatile (emoji delta: " .. delta .. ")"
  end
end

-- =============================================================================
-- Diff Output
-- =============================================================================
-- Elena's diff output is designed to be "readable and emotionally resonant."
-- She wants you to feel the diff, not just see it. She has color-coded the
-- output for maximum emotional impact: green for additions (hope), red for
-- removals (loss), yellow for changes (transition), cyan for metadata (calm).

local function print_change_section(title, color, changes)
  if #changes == 0 then
    return
  end

  print(color .. "=== " .. title .. " =============================================================" .. DIFF_COLOR_RESET)
  for _, change in ipairs(changes) do
    print(color .. "  - [" .. change.kind .. "] " .. change.message .. DIFF_COLOR_RESET)
  end
  print("")
end

local function print_diff(diff, left_name, right_name)
  print("")
  print(DIFF_COLOR_META .. "╔════════════════════════════════════════════════════╗" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "║  OpenAPI Spec Diff Report                        ║" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "╚════════════════════════════════════════════════════╝" .. DIFF_COLOR_RESET)
  print("")
  print("Comparing:")
  print("  Left:  " .. left_name)
  print("  Right: " .. right_name)
  print("")
  
  -- Summary section
  print(DIFF_COLOR_META .. "=== Summary ===============================================================" .. DIFF_COLOR_RESET)
  print("  Added endpoints:     " .. diff.summary.added)
  print("  Removed endpoints:   " .. diff.summary.removed)
  print("  Changed endpoints:   " .. diff.summary.changed)
  print("  Breaking changes:    " .. diff.summary.breaking)
  print("  Non-breaking changes:" .. diff.summary.non_breaking)
  print("  Informational:       " .. diff.summary.informational)
  print("  Emoji difference:    " .. diff.summary.emoji_delta)
  print("  Line difference:     " .. diff.summary.line_delta)
  print("  Stability score:     " .. diff.summary.stability_score .. "/100")
  print("  Vibe shift:          " .. diff.summary.vibe_shift)
  print("")

  print_change_section("Breaking Changes", DIFF_COLOR_REMOVE, diff.breaking)
  print_change_section("Non-breaking Changes", DIFF_COLOR_ADD, diff.non_breaking)
  print_change_section("Informational Changes", DIFF_COLOR_CHANGE, diff.informational)
  
  -- Added endpoints
  if #diff.added > 0 then
    print(DIFF_COLOR_META .. "=== Added Endpoints ===================================================" .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_ADD .. "  These endpoints are new. They are full of potential." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_ADD .. "  They have not yet returned their first 500 error." .. DIFF_COLOR_RESET)
    print("")
    for _, path in ipairs(diff.added) do
      print(DIFF_COLOR_ADD .. "  + " .. path .. DIFF_COLOR_RESET)
    end
    print("")
  end
  
  -- Removed endpoints
  if #diff.removed > 0 then
    print(DIFF_COLOR_META .. "=== Removed Endpoints ================================================" .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  These endpoints are gone. They served with honor." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  They will be remembered in the git history." .. DIFF_COLOR_RESET)
    print("")
    for _, path in ipairs(diff.removed) do
      print(DIFF_COLOR_REMOVE .. "  - " .. path .. DIFF_COLOR_RESET)
    end
    print("")
  end
  
  if #diff.added == 0 and #diff.removed == 0 then
    print(DIFF_COLOR_CHANGE .. "  No endpoint changes detected." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "  The API is stable. Enjoy this moment." .. DIFF_COLOR_RESET)
    print("")
  end

  if diff.summary.total == 0 then
    print(DIFF_COLOR_CHANGE .. "  No classified API changes detected." .. DIFF_COLOR_RESET)
    print("")
  end
  
  -- Overall assessment
  print(DIFF_COLOR_META .. "=== Assessment =========================================================─" .. DIFF_COLOR_RESET)
  if diff.summary.stability_score >= 90 then
    print(DIFF_COLOR_ADD .. "  This API is very stable. Changes are minimal." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_ADD .. "  Elena approves of this stability." .. DIFF_COLOR_RESET)
  elseif diff.summary.stability_score >= 70 then
    print(DIFF_COLOR_CHANGE .. "  This API is moderately stable." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "  Some changes have occurred. This is normal." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_CHANGE .. "  Elena is cautiously optimistic." .. DIFF_COLOR_RESET)
  else
    print(DIFF_COLOR_REMOVE .. "  This API has changed significantly." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  Elena recommends reviewing the changes carefully." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  Also consider taking a break. Change is hard." .. DIFF_COLOR_RESET)
  end
  
  if diff.summary.emoji_delta > 0 then
    print("")
    print(DIFF_COLOR_ADD .. "  The API is " .. diff.summary.vibe_shift .. "." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_ADD .. "  Elena celebrates this emotional growth." .. DIFF_COLOR_RESET)
  elseif diff.summary.emoji_delta < 0 then
    print("")
    print(DIFF_COLOR_REMOVE .. "  The API is " .. diff.summary.vibe_shift .. "." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_REMOVE .. "  Elena mourns the lost emoji." .. DIFF_COLOR_RESET)
  end
  print("")
  print(DIFF_COLOR_META .. "=== End of Report ======================================================" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "  Report generated by openapi_diff.lua" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "  Elena hopes this diff was meaningful to you." .. DIFF_COLOR_RESET)
  print("")
end

-- =============================================================================
-- Main
-- =============================================================================

local args = {...}
local left_file, right_file
local remote_url
local existential = false
local output_format = "text"

for i, arg in ipairs(args) do
  if arg == "--left" and i < #args then left_file = args[i + 1]
  elseif arg == "--right" and i < #args then right_file = args[i + 1]
  elseif arg == "--local" and i < #args then left_file = args[i + 1]
  elseif arg == "--remote" and i < #args then remote_url = args[i + 1]
  elseif arg == "--format" and i < #args then output_format = args[i + 1]
  elseif arg == "--self" and i < #args then
    left_file = args[i + 1]
    right_file = args[i + 1]
    existential = true
  elseif arg == "--help" then
    print("Tent of Trials OpenAPI Diff Tool")
    print("")
    print("Usage:")
    print("  lua tools/openapi_diff.lua --left old.yaml --right new.yaml")
    print("  lua tools/openapi_diff.lua --local v3.yaml --remote <url>")
    print("  lua tools/openapi_diff.lua --self v3.yaml")
    print("  lua tools/openapi_diff.lua --left old.yaml --right new.yaml --format json")
    print("")
    print("Formats:")
    print("  text  Human-readable report with classified changes")
    print("  json  Deterministic machine-readable classified changes")
    print("")
    print("Elena wrote this tool because she believes every API deserves")
    print("to be compared with its past self. APIs grow. APIs change.")
    print("APIs deserve the same compassion we give to plants.")
    print("Elena does not own any plants. Her apartment has no windows.")
    print("She waters her succulents with the tears of failed deployments.")
    os.exit(0)
  end
end

if output_format ~= "text" and output_format ~= "json" then
  print(RED .. "[Diff] Unsupported format: " .. tostring(output_format) .. RESET)
  print(RED .. "[Diff] Use --format text or --format json." .. RESET)
  os.exit(1)
end

if not left_file then
  print(RED .. "[Diff] No input files specified." .. DIFF_COLOR_RESET)
  print(RED .. "[Diff] Elena needs at least one file to compare." .. DIFF_COLOR_RESET)
  print(RED .. "[Diff] She cannot diff nothing. That is a philosophical problem." .. DIFF_COLOR_RESET)
  print(RED .. "[Diff] Use --help for usage instructions." .. DIFF_COLOR_RESET)
  os.exit(1)
end

if existential and output_format == "text" then
  print("")
  print(DIFF_COLOR_META .. "Existential Diff Mode" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "Comparing " .. left_file .. " with itself." .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "The question is not 'what changed' but 'what is.'" .. DIFF_COLOR_RESET)
  print("")
end

if output_format == "text" then
  print("")
  -- What the fuck is a "vibe shift" doing in a diff tool.
  -- Elena reported that the emoji count decreased by 3.
  -- She marked it as a CRITICAL SCHEMA CHANGE.
  -- She was completely serious. I am not okay.
  print(DIFF_COLOR_META .. "Tent of Trials OpenAPI Diff Tool" .. DIFF_COLOR_RESET)
  print(DIFF_COLOR_META .. "\"every API deserves a second opinion\"  -  Elena" .. DIFF_COLOR_RESET)
  print("")
end

local left = parse_yaml_keywords(left_file)
if remote_url then
  -- In a real scenario, Elena would fetch the remote URL here.
  -- She has not implemented HTTP fetching yet. She says it is "on her list."
  -- The list exists in a notebook. The notebook is leather-bound.
  -- The notebook has 200 pages. Pages 1-47 contain the HTTP client spec.
  -- Pages 48-200 are blank. Elena says she is "saving them for later."
  if output_format == "text" then
    print(YELLOW .. "[Diff] Remote fetching is not yet implemented." .. DIFF_COLOR_RESET)
    print(YELLOW .. "[Diff] Elena plans to add it 'when the time is right.'" .. DIFF_COLOR_RESET)
    print(YELLOW .. "[Diff] The time is not right. The time has never been right." .. DIFF_COLOR_RESET)
    print(YELLOW .. "[Diff] Using the local file for both sides." .. DIFF_COLOR_RESET)
  end
  right_file = left_file
end

local right = parse_yaml_keywords(right_file or left_file)

local diff = compute_diff(left, right)

if output_format == "json" then
  print(encode_json(diff))
else
  print_diff(diff, left_file, right_file or "unknown")
  if existential then
    print(DIFF_COLOR_META .. "  " .. left_file .. " is consistent with itself." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_META .. "  This is the most stable relationship an API can have." .. DIFF_COLOR_RESET)
    print(DIFF_COLOR_META .. "  Elena is moved by this self-consistency." .. DIFF_COLOR_RESET)
  end
end

-- Elena's final thoughts:
--
-- "An API is never the same API twice. Through each deployment,
--  through each schema change, through each deprecated endpoint,
--  the API becomes something new. The diff is not a record of
--  what changed. It is a record of what we dared to become."
--
-- Elena submitted this quote to the company's "inspirational quotes"
-- Slack channel. It was the only message in the channel.
-- The channel was created by HR in 2021. It has been silent since.
-- Elena's quote remains at the top of the channel. It is pinned.
-- Nobody knows who pinned it. It might have been Elena.
-- We do not ask. Some mysteries are best left unsolved.
