-- Regression tests for htmlclean.lua render styles (no KOReader required).
-- Run from the repo root:  luajit tests/test_htmlclean.lua
local script = arg and arg[0] or "tests/test_htmlclean.lua"
local here = script:match("^(.*)[/\\][^/\\]+$") or "."
package.path = here .. "/../plugins/wikipediazim.koplugin/?.lua;" .. package.path

local H = require("htmlclean")

local page_css = [[
:root{--bg:#111;--fg:#eee;--card:#1a1a1a;--line:#2a2a2a}
@media (prefers-color-scheme: light){:root{--bg:#fafafa;--fg:#111;--card:#fff;--line:#ddd}}
body{background:var(--bg);color:var(--fg);font:16px/1.5 serif;margin:0}
.crumb{color:#555}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(260px,1fr));gap:10px;list-style:none}
.grid li{background:var(--card);border:1px solid var(--line);padding:10px 12px}
.note{font-size:12px}
]]

local html = [[<!DOCTYPE html><html><head>
<meta charset="utf-8"><link rel="stylesheet" href="_res/vault.css">
<style>.infobox{float:right} .reference{display:none}</style>
<script>var x = "<table>";</script>
<title>Cat</title></head><body class="skin-vector">
<h1 id="firstHeading">Cat</h1>
<div class="mw-parser-output">
<p>Intro <sup class="reference">[1]</sup></p>
<table class="infobox"><tr><td>Binomial</td><td>Felis catus</td></tr></table>
<div class="hatnote">For the family, see Felidae.</div>
<p><a href="x.html"><span class="desig">Same Long Title</span> Same Long Title 1987-01</a></p>
<p><a href="y.html"><span class="desig">FM 21-76</span> Ranger Handbook</a></p>
<figure><img src="../I/cat.png"><figcaption>A cat</figcaption></figure>
<ul class="grid"><li>One</li><li>Two</li></ul>
<div style="font:14px/1.4 system-ui,sans-serif;display:flex;gap:1em"><a href="#cia">CIA</a></div>
<ol class="references"><li id="cite">ref</li></ol>
</div></body></html>]]

local function src(path)
    return "/tmp/img/" .. path:match("[^/]+$")
end

local simple = H.clean(html, { keep_images = true, image_src = src })
local full, full_css = H.clean(html, {
    keep_images = true,
    image_src = src,
    full = true,
    load_css = function(href)
        if href == "_res/vault.css" then return page_css end
    end,
})
local full_noimg = H.clean(html, { keep_images = false, full = true })

local failed = 0
local function check(cond, msg)
    if not cond then
        failed = failed + 1
        print("FAIL " .. msg)
    end
end

local function has(s, needle)
    return s and s:find(needle, 1, true) ~= nil
end

-- Simple: cropped to mw-parser-output, noise stripped, images kept.
check(not has(simple, "firstHeading"), "simple drops the page title chrome")
check(not has(simple, "infobox{float"), "simple drops embedded CSS")
check(not has(simple, "<table"), "simple drops tables")
check(not has(simple, "Felidae"), "simple drops hatnotes")
check(not has(simple, 'id="cite"'), "simple drops the references list")
check(has(simple, "<figure>") and has(simple, "A cat"), "simple keeps figures")
check(has(simple, 'src="/tmp/img/cat.png"'), "simple rewrites img src")
check(has(simple, "Intro"), "simple keeps prose")

-- Full: whole document body, elements intact, page CSS handed back separately
-- (MuPDF only reads stylesheets from <head>).
check(has(full, "firstHeading"), "full keeps the page title")
check(has(full, "<table") and has(full, "Felis catus"), "full keeps tables")
check(has(full, "Felidae"), "full keeps hatnotes")
check(has(full, 'id="cite"'), "full keeps references")
check(has(full, "<figure>"), "full keeps figures")
check(has(full, 'src="/tmp/img/cat.png"'), "full rewrites img src")
check(not has(full, "<!DOCTYPE"), "full drops the document shell")
check(not has(full, "<html"), "full drops the <html> wrapper")
check(not has(full, "<head"), "full drops the <head> wrapper")
check(not has(full, "<style"), "full moves stylesheets out of the body")
check(not has(full, "var x"), "full drops scripts")
check(not has(full, "<meta"), "full drops meta tags")

-- Full CSS: linked file inlined, variables resolved, typography kept out of
-- html/body, and grid lists de-bulleted.
check(has(full_css, "body{background-color:#fafafa"),
    "full css resolves the light-theme variables")
check(has(full_css, "background-color:#fff"), "full css rewrites background")
check(has(full_css, ".grid li{"), "full css keeps card styling")
check(has(full_css, ".grid{display:block;list-style-type:none"),
    "full css de-lists grid")
check(not has(full_css, "var("), "full css resolves every var()")
check(not has(full_css, "--bg"), "full css drops custom properties")
check(not has(full_css, "font:16px"), "full css drops body font shorthand")
check(not has(full_css, "font-size:16px"), "full css drops body font size")
check(has(full_css, ".note{font-size:0.75em}"),
    "full css relativises absolute font sizes")

-- Inline styles get the same treatment in both modes (this is what keeps
-- pandoc's 14px chapter nav from rendering tiny in articles).
for _, pair in ipairs({ { "simple", simple }, { "full", full } }) do
    local name, out = pair[1], pair[2]
    check(has(out, "font:0.875em/1.4"), name .. " relativises inline font")
    check(not has(out, "14px"), name .. " drops absolute inline font size")
    check(has(out, "display:block"), name .. " linearises inline flex")
    check(not has(out, "display:flex"), name .. " drops inline flex display")
end

-- Images off still applies in full mode.
check(not has(full_noimg, "<img"), "full drops img when images are off")
check(has(full_noimg, "<figure>"), "full keeps figure captions without images")

-- Redundant .desig previews are removed; real designations survive.
for _, pair in ipairs({ { "simple", simple }, { "full", full } }) do
    local name, out = pair[1], pair[2]
    check(not has(out, '<span class="desig">Same Long Title'),
        name .. " drops a duplicated desig preview")
    check(has(out, "Same Long Title 1987-01"),
        name .. " keeps the full link text once")
    check(has(out, '<span class="desig">FM 21-76</span>'),
        name .. " keeps a real designation span")
end

if failed > 0 then
    print(failed .. " test(s) failed")
    os.exit(1)
end
print("ALL TESTS PASSED")
