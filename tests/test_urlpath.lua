-- Regression tests for urlpath.lua (no KOReader required).
-- Run from the repo root:  luajit tests/test_urlpath.lua
local script = arg and arg[0] or "tests/test_urlpath.lua"
local here = script:match("^(.*)[/\\][^/\\]+$") or "."
package.path = here .. "/../plugins/wikipediazim.koplugin/?.lua;" .. package.path

local P = require("urlpath")

local cases = {
    -- current_url, href, expected
    { "f/declassified-intelligence.html", "../b/cia_crest_1969/index.html", "b/cia_crest_1969/index.html" },
    { "f/declassified-intelligence.html", "../index.html", "index.html" },
    { "f/declassified-intelligence.html", "../_res/vault.css", "_res/vault.css" },
    { "index.html", "f/doctrine-field-manuals.html", "f/doctrine-field-manuals.html" },
    { nil, "./Aardvark", "Aardvark" },
    { "a/b/c.html", "../../x.html", "x.html" },
    { "index.html", "../x.html", "x.html" },
    { "f/x.html", "/f/y.html", "f/y.html" },
    { "a/b/c.html", "./d/../../e.html", "a/e.html" },
    { "f/Caf%C3%A9.html", "Caf%C3%A9.html", "f/Café.html" },
    { "f/x.html", "y.html?action=raw#top", "f/y.html" },
}

local failed = 0
for _i, c in ipairs(cases) do
    local got = P.resolve(c[1], c[2])
    if got ~= c[3] then
        failed = failed + 1
        print(string.format("FAIL base=%s href=%s\n  expected %s\n  got      %s",
            tostring(c[1]), c[2], tostring(c[3]), tostring(got)))
    end
end

local function check(cond, msg)
    if not cond then
        failed = failed + 1
        print("FAIL " .. msg)
    end
end

check(P.resolve("f/x.html", "#section") == nil, "fragment-only resolves to nil")
check(P.resolve("f/x.html", "https://example.com/a") == nil, "external resolves to nil")
check(P.isExternal("https://example.com/a"), "https is external")
check(P.isExternal("mailto:a@b.c"), "mailto is external")
check(P.isExternal("//cdn.example/x"), "protocol-relative is external")
check(not P.isExternal("f/x.html"), "plain path is internal")

local c1 = P.candidates("f/x.html", "../b/y.html")
check(#c1 == 1 and c1[1] == "b/y.html", "candidates dedupe")
local c2 = P.candidates("f/x.html", "A/Apple")
check(#c2 == 2 and c2[1] == "f/A/Apple" and c2[2] == "A/Apple",
    "candidates: relative first, root-relative fallback")

if failed == 0 then
    print("ALL TESTS PASSED")
else
    print(failed .. " TEST(S) FAILED")
    os.exit(1)
end
