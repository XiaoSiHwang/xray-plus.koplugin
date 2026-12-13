--[[
    xray_wiki_tools.lua
    Local Karpathy LLM-Wiki tool definitions and spoiler-safe executor for KOReader.
    Enables the LLM to actively explore .sdr/xray_wiki/ via multi-turn Tool Calling:
      1. list_wiki_index(category?)            -- Browse index.md catalog
      2. read_wiki_pages(targets[])            -- Batch-read full Markdown pages (1-10 per call)
      3. search_wiki(keyword, category?)       -- Full-text search across Wiki pages & chunks
      4. read_chunk_notes(start_idx, end_idx)  -- Read sequential chunk plot notes
      5. read_raw_events(start_page, end_page) -- Read chronological raw timeline events

    All tools strictly enforce Horizon spoiler gating (max_page) and Anthology story_id isolation.
--]]

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local WikiStore = require(plugin_path .. "xray_wiki_store")

local M = {}

local CATEGORY_LIST = { "characters", "historical_figures", "locations", "terms" }
local MAX_PAGES_PER_CALL = 10
local MAX_TOOL_OUTPUT_CHARS = 24000

local function normKey(s)
    if type(s) ~= "string" then return "" end
    return s:lower():gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

local function trimStr(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$") or ""
end

local function truncateOut(text, limit)
    limit = limit or MAX_TOOL_OUTPUT_CHARS
    if type(text) ~= "string" then return "" end
    if #text <= limit then return text end
    return text:sub(1, limit) .. "\n...(output truncated to budget)"
end

-- Canonical protocol-neutral tool specifications
M.TOOL_SPECS = {
    {
        name = "list_wiki_index",
        description = "List entries in the book's LLM-Wiki index.md catalog. Use this to see all available characters, historical figures, locations, terms, and chunk summaries.",
        parameters = {
            type = "object",
            properties = {
                category = {
                    type = "string",
                    description = "Optional filter: 'all', 'characters', 'historical_figures', 'locations', 'terms', or 'chunks'. Defaults to 'all'.",
                },
            },
        },
    },
    {
        name = "read_wiki_pages",
        description = "Batch-read full Markdown Wiki pages by entity name, alias, or slug (up to 10 pages per call). Always batch related entities in one call to minimize turns.",
        parameters = {
            type = "object",
            properties = {
                targets = {
                    type = "array",
                    items = { type = "string" },
                    description = "List of entity names, aliases, or slugs to read (e.g. ['Ye Wenjie', 'Red Coast Base']).",
                },
                category = {
                    type = "string",
                    description = "Optional category hint: 'characters', 'historical_figures', 'locations', or 'terms'.",
                },
            },
            required = { "targets" },
        },
    },
    {
        name = "search_wiki",
        description = "Search across all Wiki entity pages and chunk plot notes for a keyword or phrase. Useful for tracing subplots, aliases, factions, or historical connections.",
        parameters = {
            type = "object",
            properties = {
                keyword = {
                    type = "string",
                    description = "Keyword or name to search for in the Wiki.",
                },
                category = {
                    type = "string",
                    description = "Optional scope: 'all', 'characters', 'historical_figures', 'locations', 'terms', or 'chunks'.",
                },
            },
            required = { "keyword" },
        },
    },
    {
        name = "read_chunk_notes",
        description = "Read chronological plot notes from ingested book chunks (1-based index range, up to 20 chunks per call). Ideal for synthesizing plot arcs and verifying narrative flow.",
        parameters = {
            type = "object",
            properties = {
                start_index = {
                    type = "integer",
                    description = "1-based start chunk index (default 1).",
                },
                end_index = {
                    type = "integer",
                    description = "1-based end chunk index (inclusive, default start_index + 14).",
                },
            },
        },
    },
    {
        name = "read_raw_events",
        description = "Read chronological raw timeline events recorded during Wiki building, optionally filtered by page range. Use this to produce an accurate, causally connected timeline.",
        parameters = {
            type = "object",
            properties = {
                start_page = {
                    type = "integer",
                    description = "Optional minimum page number.",
                },
                end_page = {
                    type = "integer",
                    description = "Optional maximum page number.",
                },
            },
        },
    },
}

-- Convert canonical tool specs into OpenAI, Anthropic, or Gemini native tool schemas
function M.getToolSchemas(protocol)
    local proto = normKey(protocol or "openai")
    if proto == "anthropic" then
        local out = {}
        for _, spec in ipairs(M.TOOL_SPECS) do
            table.insert(out, {
                name = spec.name,
                description = spec.description,
                input_schema = spec.parameters,
            })
        end
        return out
    elseif proto == "gemini" then
        local decls = {}
        for _, spec in ipairs(M.TOOL_SPECS) do
            table.insert(decls, {
                name = spec.name,
                description = spec.description,
                parameters = spec.parameters,
            })
        end
        return { { functionDeclarations = decls } }
    else
        -- OpenAI / DeepSeek / OpenRouter / Custom OpenAI-compatible format
        local out = {}
        for _, spec in ipairs(M.TOOL_SPECS) do
            table.insert(out, {
                type = "function",
                ["function"] = {
                    name = spec.name,
                    description = spec.description,
                    parameters = spec.parameters,
                },
            })
        end
        return out
    end
end

-- Create a spoiler-safe, story-scoped local Wiki tool executor bound to (wiki_dir, state, opts)
function M.createExecutor(wiki_dir, state, opts)
    opts = opts or {}
    local story_id = opts.story_id
    local max_page = tonumber(opts.max_page)
    local call_trace = {}

    local function recAllowed(rec)
        if not rec then return false end
        if story_id and rec.story_id and rec.story_id ~= "" and rec.story_id ~= story_id then
            return false
        end
        if max_page and type(rec.visible_from) == "table" and rec.visible_from.page_hint then
            if tonumber(rec.visible_from.page_hint) > max_page then
                return false
            end
        end
        return true
    end

    -- Filter individual facts/links inside a note so future-page spoilers never leak to the LLM
    local function buildSafeNoteView(category, rec)
        if not max_page then
            local on_disk = wiki_dir and WikiStore.readEntityPage(wiki_dir, category, rec.slug)
            if on_disk and #on_disk > 0 then return on_disk end
            return WikiStore.renderNoteMarkdown(category, rec)
        end
        local safe_rec = {
            slug = rec.slug,
            id = rec.id,
            name = rec.name,
            role = rec.role,
            status = rec.status,
            era = rec.era,
            story_id = rec.story_id,
            visible_from = rec.visible_from,
            updated_chunk = rec.updated_chunk,
            summary = rec.summary,
            aliases = {},
            facts = {},
            links = {},
            evidence = rec.evidence,
        }
        for _, al in ipairs(rec.aliases or {}) do
            local gate = rec.alias_visible_from and rec.alias_visible_from[al]
            if not gate or not gate.page_hint or tonumber(gate.page_hint) <= max_page then
                table.insert(safe_rec.aliases, al)
            end
        end
        for _, ft in ipairs(rec.facts or {}) do
            if not ft.page_hint or tonumber(ft.page_hint) <= max_page then
                table.insert(safe_rec.facts, ft)
            end
        end
        for _, lk in ipairs(rec.links or {}) do
            if type(lk) == "string" then
                table.insert(safe_rec.links, lk)
            elseif type(lk) == "table" then
                local gp = lk.visible_from and lk.visible_from.page_hint
                if not gp or tonumber(gp) <= max_page then
                    table.insert(safe_rec.links, lk)
                end
            end
        end
        -- If facts were trimmed by max_page, use the latest visible fact's description as summary
        if #safe_rec.facts > 0 and #(rec.facts or {}) > #safe_rec.facts then
            safe_rec.summary = safe_rec.facts[#safe_rec.facts].description or safe_rec.summary
        end
        return WikiStore.renderNoteMarkdown(category, safe_rec)
    end

    local function resolveCategories(cat_hint)
        local c = normKey(cat_hint or "all")
        if c == "characters" or c == "character" then return { "characters" } end
        if c == "historical_figures" or c == "historical_figure" then return { "historical_figures" } end
        if c == "locations" or c == "location" then return { "locations" } end
        if c == "terms" or c == "term" or c == "glossary" then return { "terms" } end
        return CATEGORY_LIST
    end

    local function execListIndex(args)
        local cat = normKey((args and args.category) or "all")
        if cat == "all" or cat == "" then
            return truncateOut(WikiStore.renderIndexMarkdown(state, {
                story_id = story_id,
                max_page = max_page,
                max_desc = 140,
            }))
        end
        if cat == "chunks" then
            local lines = { "# Wiki Chunks" }
            for i, cs in ipairs(state.chunk_summaries or {}) do
                if (not story_id or not cs.story_id or cs.story_id == story_id)
                    and (not max_page or not cs.start_page or tonumber(cs.start_page) <= max_page) then
                    table.insert(lines, string.format("%d. [%s | %s | p.%s–%s] %s",
                        i, tostring(cs.chunk_id or ""), tostring(cs.title or ""),
                        tostring(cs.start_page or "?"), tostring(cs.end_page or "?"),
                        tostring(cs.summary or "")))
                end
            end
            return truncateOut(table.concat(lines, "\n"))
        end
        local cats = resolveCategories(cat)
        local lines = {}
        for _, c in ipairs(cats) do
            table.insert(lines, "## " .. c)
            local items = {}
            for _, rec in pairs((state.notes and state.notes[c]) or {}) do
                if recAllowed(rec) then table.insert(items, rec) end
            end
            table.sort(items, function(a, b)
                local pa = (a.visible_from and a.visible_from.page_hint) or 999999
                local pb = (b.visible_from and b.visible_from.page_hint) or 999999
                if pa ~= pb then return pa < pb end
                return tostring(a.name or "") < tostring(b.name or "")
            end)
            for _, rec in ipairs(items) do
                local al = (#(rec.aliases or {}) > 0) and (" (aliases: " .. table.concat(rec.aliases, ", ") .. ")") or ""
                local pg = (rec.visible_from and rec.visible_from.page_hint) and ("p." .. tostring(rec.visible_from.page_hint)) or "p.?"
                table.insert(lines, string.format("- %s%s [%s] (%s, %d facts): %s",
                    tostring(rec.name or "?"), al, tostring(rec.slug or ""), pg,
                    #(rec.facts or {}), tostring(rec.summary or "")))
            end
        end
        return truncateOut(table.concat(lines, "\n"))
    end

    local function findMatchInWiki(target, cats)
        local tk = normKey(target)
        if tk == "" then return nil, nil end
        -- Strip wiki path prefixes or .md suffixes if the LLM passed a path like "wiki/characters/paul.md"
        local clean_slug = tk:gsub("^wiki/[^/]+/", ""):gsub("%.md$", "")
        for _, cat in ipairs(cats) do
            local bucket = (state.notes and state.notes[cat]) or {}
            if bucket[clean_slug] and recAllowed(bucket[clean_slug]) then
                return cat, bucket[clean_slug]
            end
            for slug, rec in pairs(bucket) do
                if recAllowed(rec) then
                    if normKey(slug) == clean_slug or normKey(rec.name) == tk then
                        return cat, rec
                    end
                    for _, al in ipairs(rec.aliases or {}) do
                        if normKey(al) == tk then
                            return cat, rec
                        end
                    end
                end
            end
        end
        -- Substring fallback
        for _, cat in ipairs(cats) do
            local bucket = (state.notes and state.notes[cat]) or {}
            for _, rec in pairs(bucket) do
                if recAllowed(rec) and normKey(rec.name):find(tk, 1, true) then
                    return cat, rec
                end
            end
        end
        return nil, nil
    end

    local function execReadPages(args)
        local targets = args and args.targets
        if type(targets) == "string" then targets = { targets } end
        if type(targets) ~= "table" or #targets == 0 then
            return "Error: 'targets' must be a non-empty array of entity names or slugs."
        end
        local cats = resolveCategories(args.category)
        local blocks = {}
        local missing = {}
        local count = 0
        for _, t in ipairs(targets) do
            if count >= MAX_PAGES_PER_CALL then break end
            local cat, rec = findMatchInWiki(tostring(t), cats)
            if cat and rec then
                count = count + 1
                table.insert(blocks, buildSafeNoteView(cat, rec))
            else
                table.insert(missing, tostring(t))
            end
        end
        local out = table.concat(blocks, "\n\n---\n\n")
        if #missing > 0 then
            out = out .. (out ~= "" and "\n\n" or "") .. "Not found in Wiki: " .. table.concat(missing, ", ")
        end
        return truncateOut(out ~= "" and out or "No matching Wiki pages found.")
    end

    local function execSearchWiki(args)
        local kw = trimStr((args and args.keyword) or "")
        if kw == "" then return "Error: 'keyword' is required." end
        local kl = kw:lower()
        local cat_arg = normKey((args and args.category) or "all")
        local hits = {}

        if cat_arg ~= "chunks" then
            for _, cat in ipairs(resolveCategories(cat_arg)) do
                local bucket = (state.notes and state.notes[cat]) or {}
                for _, rec in pairs(bucket) do
                    if recAllowed(rec) then
                        local md = buildSafeNoteView(cat, rec)
                        local pos = md:lower():find(kl, 1, true)
                        if pos then
                            local s = math.max(1, pos - 90)
                            local e = math.min(#md, pos + 180)
                            local snippet = md:sub(s, e):gsub("\n+", " ")
                            table.insert(hits, string.format("- [%s/%s | %s]: ...%s...",
                                cat, tostring(rec.slug), tostring(rec.name), snippet))
                            if #hits >= 25 then break end
                        end
                    end
                end
                if #hits >= 25 then break end
            end
        end

        if (cat_arg == "all" or cat_arg == "chunks") and #hits < 25 then
            for _, cs in ipairs(state.chunk_summaries or {}) do
                if (not story_id or not cs.story_id or cs.story_id == story_id)
                    and (not max_page or not cs.start_page or tonumber(cs.start_page) <= max_page) then
                    local sum = tostring(cs.summary or "")
                    if sum:lower():find(kl, 1, true) or tostring(cs.title or ""):lower():find(kl, 1, true) then
                        table.insert(hits, string.format("- [chunk:%s | %s | p.%s–%s]: %s",
                            tostring(cs.chunk_id), tostring(cs.title), tostring(cs.start_page or "?"),
                            tostring(cs.end_page or "?"), sum))
                        if #hits >= 25 then break end
                    end
                end
            end
        end

        if #hits == 0 then
            return string.format("No Wiki matches for '%s'.", kw)
        end
        return truncateOut(string.format("Found %d match(es) for '%s':\n%s", #hits, kw, table.concat(hits, "\n")))
    end

    local function execReadChunkNotes(args)
        local start_i = math.max(1, tonumber(args and args.start_index) or 1)
        local end_i = tonumber(args and args.end_index) or (start_i + 14)
        end_i = math.min(end_i, start_i + 19)
        local summaries = state.chunk_summaries or {}
        if #summaries == 0 then return "No chunk plot notes available." end

        local lines = { string.format("# Chunk Notes (%d to %d of %d)", start_i, math.min(end_i, #summaries), #summaries) }
        for i = start_i, math.min(end_i, #summaries) do
            local cs = summaries[i]
            if cs and (not story_id or not cs.story_id or cs.story_id == story_id)
                and (not max_page or not cs.start_page or tonumber(cs.start_page) <= max_page) then
                local ents = (#(cs.key_entities or {}) > 0) and (" | Entities: " .. table.concat(cs.key_entities, ", ")) or ""
                table.insert(lines, string.format("\n## %d. %s (%s | p.%s–%s)\n%s%s",
                    i, tostring(cs.title or cs.chunk_id), tostring(cs.chunk_id),
                    tostring(cs.start_page or "?"), tostring(cs.end_page or "?"),
                    tostring(cs.summary or ""), ents))
            end
        end
        return truncateOut(table.concat(lines, "\n"))
    end

    local function execReadRawEvents(args)
        local sp = tonumber(args and args.start_page) or 1
        local ep = tonumber(args and args.end_page) or 999999
        if max_page then ep = math.min(ep, max_page) end
        local lines = {}
        for _, ev in ipairs(state.raw_events or {}) do
            local p = tonumber(ev.page) or 1
            if (not story_id or not ev.story_id or ev.story_id == story_id) and p >= sp and p <= ep then
                table.insert(lines, string.format("- [Ch.%s | %s | p.%s] %s",
                    tostring(ev.chapter_index or "?"), tostring(ev.chapter or "?"),
                    tostring(ev.page or "?"), tostring(ev.event or "")))
            end
        end
        if #lines == 0 then return "No raw timeline events in the requested range." end
        return truncateOut(table.concat(lines, "\n"))
    end

    local function execute(tool_name, args)
        args = type(args) == "table" and args or {}
        local label = tostring(tool_name or "")
        if tool_name == "read_wiki_pages" and type(args.targets) == "table" then
            label = string.format("read_wiki_pages(%d)", #args.targets)
        elseif tool_name == "search_wiki" and args.keyword then
            label = string.format("search_wiki(%s)", tostring(args.keyword))
        elseif tool_name == "read_chunk_notes" then
            label = string.format("read_chunk_notes(%s..%s)", tostring(args.start_index or 1), tostring(args.end_index or ""))
        end
        table.insert(call_trace, label)

        if tool_name == "list_wiki_index" then
            return execListIndex(args)
        elseif tool_name == "read_wiki_pages" then
            return execReadPages(args)
        elseif tool_name == "search_wiki" then
            return execSearchWiki(args)
        elseif tool_name == "read_chunk_notes" then
            return execReadChunkNotes(args)
        elseif tool_name == "read_raw_events" then
            return execReadRawEvents(args)
        end
        return "Error: Unknown tool '" .. tostring(tool_name) .. "'."
    end

    return {
        execute = execute,
        getTrace = function() return call_trace end,
    }
end

return M
