#!/usr/bin/env lua
-- Test suite for is_modified.lua
-- Run with: lua is_modified_test.lua

dofile("is_modified.lua")

-- Helper to create webhook body
local function make_body(commits)
    return { commits = commits }
end

local function make_commit(modified, added, removed)
    return {
        modified = modified or {},
        added = added or {},
        removed = removed or {}
    }
end

print("Running is_modified.lua tests...\n")

-- parse_json_array tests
print("Testing parse_json_array...")
assert(parse_json_array('["src/index.ts"]')[1] == "src/index.ts", "should parse simple JSON array")
assert(#parse_json_array('["a", "b", "c"]') == 3, "should parse multiple elements")
assert(#parse_json_array('[]') == 0, "should handle empty array")
assert(parse_json_array('["src/**/*.ts"]')[1] == "src/**/*.ts", "should handle glob patterns")
assert(parse_json_array({"already", "table"})[1] == "already", "should pass through Lua tables")
print("  parse_json_array: OK")

-- Exact path matching
print("Testing exact path matching...")
assert(is_modified(make_body({ make_commit({"src/index.ts"}) }), {"src/index.ts"}) == true, "should match exact path")
assert(is_modified(make_body({ make_commit({"src/index.ts"}) }), {"src/other.ts"}) == false, "should not match different path")
assert(is_modified(make_body({ make_commit({"src/index.ts"}) }), {"index.ts"}) == false, "should not match partial path")
print("  exact path matching: OK")

-- Glob ** (recursive)
print("Testing glob ** patterns...")
assert(is_modified(make_body({ make_commit({"src/file.ts"}) }), {"src/**"}) == true, "** should match files in directory")
assert(is_modified(make_body({ make_commit({"src/deep/nested/file.ts"}) }), {"src/**"}) == true, "** should match deeply nested")
assert(is_modified(make_body({ make_commit({"src/components/Button.ts"}) }), {"src/**/*.ts"}) == true, "**/*.ts should match .ts recursively")
assert(is_modified(make_body({ make_commit({"src/components/Button.js"}) }), {"src/**/*.ts"}) == false, "**/*.ts should not match .js")
assert(is_modified(make_body({ make_commit({"any/path/file.lua"}) }), {"**/file.lua"}) == true, "** at start should match any prefix")
print("  glob ** patterns: OK")

-- Glob * (single level)
print("Testing glob * patterns...")
assert(is_modified(make_body({ make_commit({"src/file.ts"}) }), {"src/*.ts"}) == true, "* should match files in directory")
assert(is_modified(make_body({ make_commit({"src/nested/file.ts"}) }), {"src/*.ts"}) == false, "* should NOT match nested paths")
assert(is_modified(make_body({ make_commit({"src/anything.ts"}) }), {"src/*"}) == true, "* should match any filename")
print("  glob * patterns: OK")

-- Glob ? (single char)
print("Testing glob ? patterns...")
assert(is_modified(make_body({ make_commit({"src/file1.ts"}) }), {"src/file?.ts"}) == true, "? should match single char")
assert(is_modified(make_body({ make_commit({"src/file12.ts"}) }), {"src/file?.ts"}) == false, "? should not match multiple chars")
assert(is_modified(make_body({ make_commit({"src/file.ts"}) }), {"src/file?.ts"}) == false, "? should not match zero chars")
print("  glob ? patterns: OK")

-- Added files
print("Testing added files...")
assert(is_modified(make_body({ make_commit({}, {"src/new.ts"}) }), {"src/**"}) == true, "should trigger on added files")
assert(is_modified(make_body({ make_commit({}, {"docs/readme.md"}) }), {"src/**"}) == false, "should not trigger on non-matching added")
print("  added files: OK")

-- Removed files
print("Testing removed files...")
assert(is_modified(make_body({ make_commit({}, {}, {"src/deleted.ts"}) }), {"src/**"}) == true, "should trigger on removed files")
assert(is_modified(make_body({ make_commit({}, {}, {"docs/old.md"}) }), {"src/**"}) == false, "should not trigger on non-matching removed")
print("  removed files: OK")

-- Multiple patterns
print("Testing multiple patterns...")
assert(is_modified(make_body({ make_commit({"src/file.ts"}) }), {"src/**", "pkg/**"}) == true, "should match first pattern")
assert(is_modified(make_body({ make_commit({"pkg/util.go"}) }), {"src/**", "pkg/**"}) == true, "should match second pattern")
assert(is_modified(make_body({ make_commit({"docs/readme.md"}) }), {"src/**", "pkg/**"}) == false, "should not match when no pattern matches")
print("  multiple patterns: OK")

-- Multiple commits
print("Testing multiple commits...")
assert(is_modified(make_body({ make_commit({"src/a.ts"}), make_commit({"docs/b.md"}) }), {"src/**"}) == true, "should match in first commit")
assert(is_modified(make_body({ make_commit({"docs/a.md"}), make_commit({"src/b.ts"}) }), {"src/**"}) == true, "should match in second commit")
assert(is_modified(make_body({ make_commit({"docs/a.md"}), make_commit({"docs/b.md"}) }), {"src/**"}) == false, "should not match if no commit matches")
print("  multiple commits: OK")

-- Edge cases
print("Testing edge cases...")
assert(is_modified({}, {"src/**"}) == false, "should return false for nil commits (branch deletion)")
assert(is_modified(make_body({}), {"src/**"}) == false, "should return false for empty commits array")
assert(is_modified(make_body({{ added = {"src/file.ts"} }}), {"src/**"}) == true, "should handle commit with nil modified")
assert(is_modified(make_body({{}}), {"src/**"}) == false, "should handle commit with all nil arrays")
print("  edge cases: OK")

-- JSON string input (Terraform integration)
print("Testing JSON string input...")
assert(is_modified(make_body({ make_commit({"src/file.ts"}) }), '["src/**"]') == true, "should accept JSON array string")
assert(is_modified(make_body({ make_commit({"pkg/util.go"}) }), '["src/**", "pkg/**"]') == true, "should accept JSON with multiple patterns")
assert(is_modified(make_body({ make_commit({"docs/readme.md"}) }), '["src/**"]') == false, "JSON input should correctly not match")
print("  JSON string input: OK")

-- Lua level-1 long string syntax [=[...]=] (used to avoid ]]] ambiguity)
print("Testing Lua level-1 long string syntax...")
local json_level1 = [=[ ["packages/agent-runtime/**"] ]=]
assert(is_modified(make_body({ make_commit({"packages/agent-runtime/file.py"}) }), json_level1) == true,
    "level-1 long string should work with matching files")
assert(is_modified(make_body({ make_commit({"packages/other/file.py"}) }), json_level1) == false,
    "level-1 long string should correctly not match")
-- Test the exact pattern that will be used in production
local production_json = [=[["packages/agent-runtime/**"]]=]
assert(is_modified(make_body({ make_commit({"packages/agent-runtime/test.py"}) }), production_json) == true,
    "production pattern with level-1 long string should match")
print("  Lua level-1 long string syntax: OK")

-- Special characters
print("Testing special characters...")
assert(is_modified(make_body({ make_commit({"src/file.test.ts"}) }), {"src/**/*.ts"}) == true, "should handle dots in filename")
assert(is_modified(make_body({ make_commit({"src/my-component.ts"}) }), {"src/**"}) == true, "should handle hyphens")
assert(is_modified(make_body({ make_commit({"src/my_file.ts"}) }), {"src/**"}) == true, "should handle underscores")
print("  special characters: OK")

-- Real GitHub webhook payload test (agent-runtime push to main)
-- This is a real payload that should trigger the agent-runtime-sensor
print("Testing real GitHub webhook payload...")
local real_github_payload = {
    ref = "refs/heads/main",
    before = "6c10591aa194ee0bfeb918932d92bdf82b63600c",
    after = "a639767ac43de47af26b4a2dac77fdea88f7c78e",
    repository = {
        id = 817432348,
        full_name = "implentio/stack",
        private = true
    },
    commits = {
        {
            id = "a639767ac43de47af26b4a2dac77fdea88f7c78e",
            distinct = true,
            message = "feat(agent): add camelot-based rate card parsing (#1214)",
            added = {
                "packages/agent-runtime/.claude/commands/import-carrier-rates.md",
                "packages/agent-runtime/.claude/knowledge/das-edas.md",
                "packages/agent-runtime/.claude/skills/detecting-pdf-type/SKILL.md",
                "packages/agent-runtime/.claude/skills/detecting-pdf-type/detect_pdf_type.py",
                "packages/agent-runtime/.claude/skills/extracting-pdf-tables/SKILL.md",
                "packages/agent-runtime/.claude/skills/extracting-pdf-tables/extract_tables.py",
                "packages/agent-runtime/.claude/skills/extracting-pdf-with-ocr/SKILL.md",
                "packages/agent-runtime/.claude/skills/extracting-pdf-with-ocr/ocr_pdf.py",
                "packages/agent-runtime/.claude/skills/inserting-service-charge-types/SKILL.md",
                "packages/agent-runtime/.claude/skills/inserting-service-charge-types/insert_service_charge_type.py",
                "packages/agent-runtime/.claude/skills/parsing-rate-cards/SKILL.md",
                "packages/agent-runtime/.claude/skills/parsing-rate-cards/insert_rates.py",
                "packages/agent-runtime/Taskfile.yaml",
                "packages/agent-runtime/tests/automated/test_detect_pdf_type.py",
                "packages/agent-runtime/tests/automated/test_insert_rates.py",
                "packages/agent-runtime/tests/automated/test_ocr_pdf.py"
            },
            removed = {},
            modified = {
                "environments/development/environment.yaml",
                "environments/development/us-west-2/implentio_workflows/terragrunt.hcl",
                "environments/production/environment.yaml",
                "environments/production/us-west-2/implentio_workflows/terragrunt.hcl",
                "packages/agent-runtime/.claude/commands/import-carrier-zones.md",
                "packages/agent-runtime/Containerfile",
                "packages/agent-runtime/SYSTEM_PROMPT.md",
                "packages/agent-runtime/init-db.sql",
                "packages/agent-runtime/pyproject.toml",
                "packages/agent-runtime/tests/automated/test_insert_das_zones.py",
                "packages/agent-runtime/uv.lock"
            }
        }
    },
    head_commit = {
        id = "a639767ac43de47af26b4a2dac77fdea88f7c78e"
    }
}

-- Test with the exact pattern used in the sensor: ["packages/agent-runtime/**"]
assert(is_modified(real_github_payload, '["packages/agent-runtime/**"]') == true,
    "real payload with agent-runtime files should trigger with packages/agent-runtime/** pattern")

-- Test with Lua table pattern
assert(is_modified(real_github_payload, {"packages/agent-runtime/**"}) == true,
    "real payload should trigger with Lua table pattern")

-- Test that non-matching pattern doesn't trigger
assert(is_modified(real_github_payload, '["packages/some-other-package/**"]') == false,
    "real payload should NOT trigger for non-matching package pattern")

-- Test pattern that only matches environments (not agent-runtime)
assert(is_modified(real_github_payload, '["environments/**"]') == true,
    "real payload should trigger for environments/** pattern (modified files)")

print("  real GitHub webhook payload: OK")

-- Test payload with no matching files (check_run event structure - no commits)
print("Testing non-push event payloads...")
local check_run_payload = {
    action = "completed",
    check_run = {
        name = "test-agent-runtime",
        conclusion = "success"
    },
    repository = {
        full_name = "implentio/stack"
    }
    -- Note: no commits field
}
assert(is_modified(check_run_payload, '["packages/agent-runtime/**"]') == false,
    "check_run event (no commits) should return false")

print("  non-push event payloads: OK")

print("\n✓ All tests passed!")
