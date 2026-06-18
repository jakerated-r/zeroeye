local function run(command)
  local handle = assert(io.popen(command .. " 2>&1"))
  local output = handle:read("*all")
  local ok = handle:close()
  if not ok then
    error("command failed: " .. command .. "\n" .. output)
  end
  return output
end

local function assert_contains(output, needle)
  if not output:find(needle, 1, true) then
    error("expected output to contain " .. needle .. "\n" .. output)
  end
end

local base = "tools/fixtures/openapi_diff/base.yaml"
local changed = "tools/fixtures/openapi_diff/changed.yaml"

local json = run("lua tools/openapi_diff.lua --left " .. base .. " --right " .. changed .. " --format json")
assert_contains(json, [["breaking":4]])
assert_contains(json, [["non_breaking":4]])
assert_contains(json, [["informational":1]])
assert_contains(json, [["kind":"removed_path"]])
assert_contains(json, [["kind":"removed_method"]])
assert_contains(json, [["kind":"removed_response_field"]])
assert_contains(json, [["kind":"narrowed_enum"]])
assert_contains(json, [["kind":"added_optional_field"]])
assert_contains(json, [["kind":"added_endpoint"]])
assert_contains(json, [["kind":"operation_id_changed"]])

local text = run("lua tools/openapi_diff.lua --left " .. base .. " --right " .. changed)
assert_contains(text, "Breaking changes:")
assert_contains(text, "Non-breaking changes:")
assert_contains(text, "Informational:")
assert_contains(text, "[narrowed_enum]")

local self_json = run("lua tools/openapi_diff.lua --self " .. base .. " --format json")
assert_contains(self_json, [["total":0]])

print("openapi_diff tests passed")
