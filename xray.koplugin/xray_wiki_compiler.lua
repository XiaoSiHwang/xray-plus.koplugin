--[[
    xray_wiki_compiler.lua
    Pure Wiki-First two-stage compiler:
      Stage 1 (Build Wiki):
        - selectBuildContext(): local index.md + matched Wiki note pages retrieval
        - applyChunkWikiUpdate(): updates ONLY .sdr/xray_wiki/ Markdown knowledge pages,
          index.md, log.md, chunk summaries, and raw timeline facts (does NOT touch xray_cache.lua).
      Stage 2 (Analyze from Wiki):
        - buildAnalysisBatches(): builds 1 or 2 bounded pure-Wiki dossiers (no raw book text)
        - applyWikiAnalysisResult(): applies merges, contradiction resolutions, and synthesized
          Characters, Historical Figures, Plot Arcs, Timeline, Locations, and Terms back into
          the Wiki and state.analyzed.
        - publishAnalyzedXRay(): deterministically publishes state.analyzed into XRayPlugin and
          xray_cache.lua while preserving spoiler gates, wikilinks, and reader manual edits.
      Local Wiki Lookup:
        - lookupInWiki(): answers single-word lookups directly from the local Wiki when available.
--]]

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local WikiStore = require(plugin_path .. "xray_wiki_store")

local M = {}

M.DEFAULT_INDEX_BUDGET = 12000
M.DEFAULT_PAGES_BUDGET = 18000
M.SPLIT_NOTE_THRESHOLD = 60
M.SPLIT_INDEX_THRESHOLD = 28000

local CATEGORY_LIST = { "characters", "historical_figures", "locations", "terms" }

local function normKey(s)
    if type(s) ~= "string" then return "" end
    return s:lower():gsub("%s+", " "):gsub("^%s+", ""):gsub("%s+$", "")
end

local function trimStr(s)
    if type(s) ~= "string" then return "" end
    return s:match("^%s*(.-)%s*$") or ""
end

local function copyTable(t)
    if type(t) ~= "table" then return t end
    local res = {}
    for k, v in pairs(t) do
        res[k] = copyTable(v)
    end
    return res
end

local function hasAlias(aliases, candidate)
    local ck = normKey(candidate)
    if ck == "" then return true end
    for _, a in ipairs(aliases or {}) do
        if normKey(a) == ck then return true end
    end
    return false
end

local function addAlias(rec, alias, gate)
    local clean = trimStr(alias)
    if clean == "" or normKey(clean) == normKey(rec.name) then return end
    rec.aliases = rec.aliases or {}
    if not hasAlias(rec.aliases, clean) then
        table.insert(rec.aliases, clean)
        if gate then
            rec.alias_visible_from = rec.alias_visible_from or {}
            rec.alias_visible_from[clean] = copyTable(gate)
        end
    end
end

local function mergeLinks(target, incoming_links, default_gate)
    if type(incoming_links) ~= "table" then return end
    target.links = target.links or {}
    local by_key = {}
    for _, lk in ipairs(target.links) do
        local name = type(lk) == "table" and lk.name or lk
        if type(name) == "string" and name ~= "" then
            by_key[normKey(name)] = lk
        end
    end

    for _, raw in ipairs(incoming_links) do
        local name, rel, gate
        if type(raw) == "string" then
            name = trimStr(raw)
        elseif type(raw) == "table" then
            name = trimStr(raw.name or raw.target or "")
            rel = trimStr(raw.relation or raw.label or raw.type or "")
            gate = raw.visible_from
        end
        if name ~= "" and normKey(name) ~= normKey(target.name) then
            local k = normKey(name)
            local existing = by_key[k]
            if existing then
                if type(existing) == "string" then
                    for i, lk in ipairs(target.links) do
                        if lk == existing then
                            local upgraded = {
                                name = name,
                                relation = (rel and rel ~= "") and rel or nil,
                                visible_from = copyTable(gate or default_gate),
                            }
                            target.links[i] = upgraded
                            by_key[k] = upgraded
                            break
                        end
                    end
                elseif type(existing) == "table" and rel and rel ~= "" then
                    if not existing.relation or #rel > #existing.relation then
                        existing.relation = rel
                    end
                end
            else
                local entry = {
                    name = name,
                    relation = (rel and rel ~= "") and rel or nil,
                    visible_from = copyTable(gate or default_gate),
                }
                table.insert(target.links, entry)
                by_key[k] = entry
            end
        end
    end
end

local function sortChrono(list)
    if type(list) ~= "table" or #list <= 1 then return end
    table.sort(list, function(a, b)
        local ca, cb = tonumber(a.chapter_index) or 0, tonumber(b.chapter_index) or 0
        if ca ~= cb then return ca < cb end
        local pa, pb = tonumber(a.page_hint or a.page) or 0, tonumber(b.page_hint or b.page) or 0
        return pa < pb
    end)
end

local function resolveCategory(raw_cat)
    local c = normKey(raw_cat or "")
    if c == "character" or c == "characters" or c == "person" then return "characters" end
    if c == "historical_figure" or c == "historical_figures" or c == "history" then return "historical_figures" end
    if c == "location" or c == "locations" or c == "place" then return "locations" end
    if c == "term" or c == "terms" or c == "glossary" or c == "concept" then return "terms" end
    return "characters"
end

function M.findNoteRecord(bucket, name, story_id)
    if type(bucket) ~= "table" or not name or name == "" then return nil end
    local slug = WikiStore.slugify(name, story_id)
    if bucket[slug] then return bucket[slug] end

    local target_key = normKey(name)
    for _, rec in pairs(bucket) do
        local story_ok = (not story_id or story_id == "" or not rec.story_id or rec.story_id == "" or rec.story_id == story_id)
        if story_ok then
            if normKey(rec.name) == target_key then
                return rec
            end
            for _, al in ipairs(rec.aliases or {}) do
                if normKey(al) == target_key then
                    return rec
                end
            end
        end
    end
    return nil
end

M.findEntityRecord = M.findNoteRecord

local function textContainsName(lower_text, name)
    if not lower_text or lower_text == "" or not name or name == "" then return false end
    local clean = normKey(name)
    if #clean < 2 then return false end
    return lower_text:find(clean, 1, true) ~= nil
end

-- ============================================================================
-- STAGE 1: BUILD WIKI (Chunk -> .sdr/xray_wiki/ Markdown Knowledge Base)
-- ============================================================================

function M.selectBuildContext(wiki_dir, state, chunk_text, prev_active_slugs, opts)
    opts = opts or {}
    local index_budget = opts.index_budget or M.DEFAULT_INDEX_BUDGET
    local pages_budget = opts.pages_budget or M.DEFAULT_PAGES_BUDGET
    local story_id = opts.story_id
    local max_page = opts.max_page

    local index_md = WikiStore.renderIndexMarkdown(state, {
        story_id = story_id,
        max_page = max_page,
        max_desc = 100,
    })
    if #index_md > index_budget then
        index_md = index_md:sub(1, index_budget) .. "\n...(index truncated to budget)"
    end

    local prev_set = {}
    for _, s in ipairs(prev_active_slugs or {}) do prev_set[s] = true end

    local lower_chunk = type(chunk_text) == "string" and chunk_text:lower() or ""
    local candidates = {}

    for _, cat in ipairs(CATEGORY_LIST) do
        local bucket = (state.notes and state.notes[cat]) or {}
        for slug, rec in pairs(bucket) do
            local story_ok = (not story_id or story_id == "" or not rec.story_id or rec.story_id == "" or rec.story_id == story_id)
            local page_ok = (not max_page or not rec.visible_from or not rec.visible_from.page_hint or tonumber(rec.visible_from.page_hint) <= max_page)
            if story_ok and page_ok then
                local score = 0
                if textContainsName(lower_chunk, rec.name) then
                    score = score + 10
                else
                    for _, al in ipairs(rec.aliases or {}) do
                        if textContainsName(lower_chunk, al) then
                            score = score + 8
                            break
                        end
                    end
                end
                if prev_set[slug] then score = score + 5 end
                if score > 0 then
                    table.insert(candidates, { category = cat, slug = slug, rec = rec, score = score })
                end
            end
        end
    end

    table.sort(candidates, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return tostring(a.rec.name or "") < tostring(b.rec.name or "")
    end)

    local page_blocks = {}
    local used_chars = 0
    local selected_slugs = {}

    for _, cand in ipairs(candidates) do
        local md = wiki_dir and WikiStore.readEntityPage(wiki_dir, cand.category, cand.slug)
            or WikiStore.renderNoteMarkdown(cand.category, cand.rec)
        if #md > 1800 then
            md = md:sub(1, 1800) .. "\n...(truncated)"
        end
        if used_chars + #md + 4 <= pages_budget then
            table.insert(page_blocks, md)
            table.insert(selected_slugs, cand.slug)
            used_chars = used_chars + #md + 4
        else
            break
        end
    end

    local prev_summary = ""
    if type(state.chunk_summaries) == "table" and #state.chunk_summaries > 0 then
        for i = #state.chunk_summaries, 1, -1 do
            local cs = state.chunk_summaries[i]
            if not story_id or not cs.story_id or cs.story_id == story_id then
                prev_summary = string.format("[%s | p.%s–%s] %s",
                    tostring(cs.title or cs.chunk_id),
                    tostring(cs.start_page or "?"),
                    tostring(cs.end_page or "?"),
                    tostring(cs.summary or ""))
                break
            end
        end
    end

    return {
        index_markdown = index_md,
        relevant_pages_markdown = (#page_blocks > 0) and table.concat(page_blocks, "\n\n---\n\n") or "None",
        selected_slugs = selected_slugs,
        prev_chunk_summary = prev_summary,
    }
end

-- Pure Stage 1 updater: persists raw chunk facts into .sdr/xray_wiki/ ONLY (does NOT mutate xray_cache.lua).
function M.applyChunkWikiUpdate(wiki_dir, state, patch, chunk_meta, opts)
    opts = opts or {}
    if type(state) ~= "table" or type(patch) ~= "table" then
        return { active_slugs = {}, touched_pages = 0 }
    end

    chunk_meta = chunk_meta or {}
    local chunk_id = chunk_meta.chunk_id or "chunk_001"
    local ch_idx = (type(chunk_meta.chapter_indices) == "table" and chunk_meta.chapter_indices[1])
        or chunk_meta.toc_index or 1
    local ch_title = chunk_meta.title or ("Chunk " .. tostring(chunk_meta.index or 1))
    local start_page = tonumber(chunk_meta.start_page) or 1
    local end_page = tonumber(chunk_meta.end_page) or start_page
    if end_page < start_page then end_page = start_page end
    local story_id = chunk_meta.story_id
    local story_title = chunk_meta.story_title
    local is_blocked_fn = opts.is_blocked_fn

    local function clampPage(p)
        local n = tonumber(p)
        if not n then return start_page end
        return math.max(start_page, math.min(end_page, n))
    end

    local function makeGate(raw_page)
        local p = clampPage(raw_page)
        local pct = 0.0
        if end_page > start_page then
            pct = math.floor(((p - start_page) / (end_page - start_page)) * 10000 + 0.5) / 10000
        end
        return {
            chapter_index = ch_idx,
            chapter_title = ch_title,
            page_hint = p,
            chapter_pct = pct,
            ch_start_page = start_page,
            ch_end_page = end_page,
        }
    end

    state.notes = state.notes or {}
    local active_slugs = {}
    local active_seen = {}
    local key_names = {}
    local dirty_pages = {}
    local touched_pages = 0

    local function upsertNote(category, item)
        if type(item) ~= "table" then return end
        local name = trimStr(item.name or item.title or item.term or "")
        if name == "" then return end
        if is_blocked_fn and is_blocked_fn(category, name, story_id) then return end

        state.notes[category] = state.notes[category] or {}
        local bucket = state.notes[category]
        local rec = M.findNoteRecord(bucket, name, story_id)
        local gate = makeGate(item.page or item.first_seen_page or item.page_hint)
        local note_fact = trimStr(item.fact or item.notes or item.state_update or item.summary or item.description or "")
        local summary = trimStr(item.summary or item.description or note_fact)

        if not rec then
            local slug = WikiStore.slugify(name, story_id)
            rec = {
                id = category:sub(1, 4) .. "_" .. slug,
                slug = slug,
                name = name,
                role = trimStr(item.role or ""),
                status = trimStr(item.status or (category == "characters" and "alive" or "")),
                era = trimStr(item.era or ""),
                summary = summary,
                aliases = {},
                alias_visible_from = {},
                visible_from = copyTable(gate),
                facts = {},
                links = {},
                evidence = {},
                story_id = story_id,
                story_title = story_title,
                updated_chunk = chunk_id,
            }
            bucket[slug] = rec
        else
            if summary ~= "" then rec.summary = summary end
            if item.role and trimStr(item.role) ~= "" then rec.role = trimStr(item.role) end
            if item.status and trimStr(item.status) ~= "" then rec.status = trimStr(item.status) end
            if item.era and trimStr(item.era) ~= "" then rec.era = trimStr(item.era) end
            rec.updated_chunk = chunk_id
        end

        for _, al in ipairs(item.aliases or {}) do
            addAlias(rec, al, gate)
        end
        if normKey(name) ~= normKey(rec.name) then
            addAlias(rec, name, gate)
        end

        -- Append chronological fact entry with spoiler coordinate AND cumulative profile
        if note_fact ~= "" or summary ~= "" then
            local state_desc = summary
            if state_desc ~= "" and note_fact ~= "" and not state_desc:find(note_fact, 1, true) then
                state_desc = state_desc .. "\n\n" .. note_fact
            elseif state_desc == "" then
                state_desc = note_fact
            end
            rec.facts = rec.facts or {}
            local replaced = false
            for _, f in ipairs(rec.facts) do
                if f.chunk_id == chunk_id then
                    f.fact = note_fact ~= "" and note_fact or summary
                    f.description = state_desc
                    if item.role and trimStr(item.role) ~= "" then f.role = trimStr(item.role) end
                    if item.status and trimStr(item.status) ~= "" then f.status = trimStr(item.status) end
                    replaced = true
                    break
                end
            end
            if not replaced then
                table.insert(rec.facts, {
                    chunk_id = chunk_id,
                    chapter_index = gate.chapter_index,
                    chapter_title = gate.chapter_title,
                    page_hint = gate.page_hint,
                    chapter_pct = gate.chapter_pct,
                    ch_start_page = gate.ch_start_page,
                    ch_end_page = gate.ch_end_page,
                    role = (item.role and trimStr(item.role) ~= "") and trimStr(item.role) or rec.role,
                    status = (item.status and trimStr(item.status) ~= "") and trimStr(item.status) or rec.status,
                    fact = note_fact ~= "" and note_fact or summary,
                    description = state_desc,
                    evidence = trimStr(item.evidence or ("Chunk " .. chunk_id)),
                })
                sortChrono(rec.facts)
            end
        end

        mergeLinks(rec, item.links or item.related, gate)

        rec.evidence = rec.evidence or {}
        local cite = string.format("%s (%s, p.%d)", chunk_id, ch_title, gate.page_hint)
        local has_cite = false
        for _, ev in ipairs(rec.evidence) do
            if ev == cite then has_cite = true; break end
        end
        if not has_cite then table.insert(rec.evidence, cite) end

        dirty_pages[category .. ":" .. rec.slug] = { category = category, rec = rec }
        if not active_seen[rec.slug] then
            active_seen[rec.slug] = true
            table.insert(active_slugs, rec.slug)
            table.insert(key_names, rec.name)
        end
    end

    -- Support unified wiki_notes array (primary Stage 1 schema) as well as categorized arrays
    if type(patch.wiki_notes) == "table" then
        for _, item in ipairs(patch.wiki_notes) do
            if type(item) == "table" then
                upsertNote(resolveCategory(item.type or item.category), item)
            end
        end
    end
    for _, cat in ipairs(CATEGORY_LIST) do
        if type(patch[cat]) == "table" then
            for _, item in ipairs(patch[cat]) do
                upsertNote(cat, item)
            end
        end
    end

    -- Raw plot events recorded in Wiki (to be synthesized into final Timeline in Stage 2)
    local raw_events = patch.raw_events or patch.events or patch.timeline_events
    if type(raw_events) == "table" then
        state.raw_events = state.raw_events or {}
        for _, ev in ipairs(raw_events) do
            if type(ev) == "table" then
                local text = trimStr(ev.event or ev.summary or "")
                if text ~= "" then
                    local ev_page = clampPage(ev.page)
                    local ev_ch = trimStr(ev.chapter or ch_title)
                    local dup = false
                    for _, existing in ipairs(state.raw_events) do
                        if existing.chunk_id == chunk_id and normKey(existing.event) == normKey(text) then
                            dup = true; break
                        end
                    end
                    if not dup then
                        table.insert(state.raw_events, {
                            chunk_id = chunk_id,
                            chapter = ev_ch,
                            chapter_index = tonumber(ev.chapter_index) or ch_idx,
                            page = ev_page,
                            event = text,
                            story_id = story_id,
                            story_title = story_title,
                        })
                    end
                end
            end
        end
        sortChrono(state.raw_events)
    end

    -- Chunk plot note
    local chunk_summary = trimStr(patch.chunk_summary or patch.plot_notes or "")
    local chunk_rec = {
        chunk_id = chunk_id,
        title = ch_title,
        chapter_index = ch_idx,
        start_page = start_page,
        end_page = end_page,
        story_id = story_id,
        story_title = story_title,
        summary = chunk_summary,
        key_entities = key_names,
    }
    state.chunk_summaries = state.chunk_summaries or {}
    local replaced_cs = false
    for i, cs in ipairs(state.chunk_summaries) do
        if cs.chunk_id == chunk_id then
            state.chunk_summaries[i] = chunk_rec
            replaced_cs = true
            break
        end
    end
    if not replaced_cs then
        table.insert(state.chunk_summaries, chunk_rec)
    end
    state.chunks_since_analysis = (state.chunks_since_analysis or 0) + 1

    if wiki_dir then
        WikiStore.ensureWikiScaffold(wiki_dir)
        for _, item in pairs(dirty_pages) do
            WikiStore.writeEntityPage(wiki_dir, item.category, item.rec)
            touched_pages = touched_pages + 1
        end
        WikiStore.writeChunkSummaryPage(wiki_dir, chunk_rec)
        WikiStore.writeIndex(wiki_dir, state)
        WikiStore.saveState(wiki_dir, state)
        WikiStore.appendLog(wiki_dir, "build_chunk",
            string.format("%s (%s, p.%d-%d)", chunk_id, ch_title, start_page, end_page),
            string.format("Updated %d Wiki note page(s); raw events: %d.", touched_pages, #(state.raw_events or {})))
    end

    return {
        active_slugs = active_slugs,
        touched_pages = touched_pages,
        chunk_summary = chunk_summary,
    }
end

-- ============================================================================
-- STAGE 2: ANALYZE FROM WIKI (Wiki -> Characters, Plot, Timeline, Locations, Terms)
-- ============================================================================

function M.buildAnalysisBatches(wiki_dir, state, opts)
    opts = opts or {}
    local story_id = opts.story_id
    local max_page = opts.max_page
    local max_pages_budget = opts.pages_budget or 42000

    local index_md = WikiStore.renderIndexMarkdown(state, {
        story_id = story_id,
        max_page = max_page,
        max_desc = 140,
    })

    local total_notes = 0
    local allowed_by_cat = {}
    for _, cat in ipairs(CATEGORY_LIST) do
        allowed_by_cat[cat] = {}
        for _, rec in pairs((state.notes and state.notes[cat]) or {}) do
            local story_ok = (not story_id or story_id == "" or not rec.story_id or rec.story_id == "" or rec.story_id == story_id)
            local page_ok = (not max_page or not rec.visible_from or not rec.visible_from.page_hint or tonumber(rec.visible_from.page_hint) <= max_page)
            if story_ok and page_ok then
                table.insert(allowed_by_cat[cat], rec)
                total_notes = total_notes + 1
            end
        end
        table.sort(allowed_by_cat[cat], function(a, b)
            local fa = #(a.facts or {})
            local fb = #(b.facts or {})
            if fa ~= fb then return fa > fb end
            return tostring(a.name or "") < tostring(b.name or "")
        end)
    end

    local function collectDossier(categories, include_chunks, include_events)
        local blocks = {}
        local used = 0
        for _, cat in ipairs(categories) do
            for _, rec in ipairs(allowed_by_cat[cat] or {}) do
                local md = wiki_dir and WikiStore.readEntityPage(wiki_dir, cat, rec.slug)
                    or WikiStore.renderNoteMarkdown(cat, rec)
                if #md > 3600 then md = md:sub(1, 3600) .. "\n..." end
                if used + #md + 4 > max_pages_budget then break end
                table.insert(blocks, md)
                used = used + #md + 4
            end
        end
        if include_chunks and #(state.chunk_summaries or {}) > 0 then
            local cs_lines = { "## Wiki Chunk Plot Notes" }
            for _, cs in ipairs(state.chunk_summaries) do
                if (not story_id or not cs.story_id or cs.story_id == story_id)
                    and (not max_page or not cs.start_page or cs.start_page <= max_page) then
                    table.insert(cs_lines, string.format("- [%s | %s | p.%s–%s] %s",
                        tostring(cs.chunk_id or ""), tostring(cs.title or ""),
                        tostring(cs.start_page or "?"), tostring(cs.end_page or "?"),
                        tostring(cs.summary or "")))
                end
            end
            table.insert(blocks, table.concat(cs_lines, "\n"))
        end
        if include_events and #(state.raw_events or {}) > 0 then
            local ev_lines = { "## Wiki Raw Events" }
            for _, ev in ipairs(state.raw_events) do
                if (not story_id or not ev.story_id or ev.story_id == story_id)
                    and (not max_page or not ev.page or tonumber(ev.page) <= max_page) then
                    table.insert(ev_lines, string.format("- [%s | ch.%s | p.%s] %s",
                        tostring(ev.chapter or "?"), tostring(ev.chapter_index or "?"),
                        tostring(ev.page or "?"), tostring(ev.event or "")))
                end
            end
            table.insert(blocks, table.concat(ev_lines, "\n"))
        end
        return table.concat(blocks, "\n\n---\n\n")
    end

    local need_split = (total_notes > M.SPLIT_NOTE_THRESHOLD) or (#index_md > M.SPLIT_INDEX_THRESHOLD)
    if not need_split then
        return {
            {
                scope = "all",
                index_markdown = index_md,
                dossier_markdown = collectDossier(CATEGORY_LIST, true, true),
            }
        }
    end

    local compact_index = #index_md > 16000 and (index_md:sub(1, 16000) .. "\n...(index trimmed)") or index_md
    return {
        {
            scope = "characters_plot",
            index_markdown = compact_index,
            dossier_markdown = collectDossier({ "characters", "historical_figures" }, true, false),
        },
        {
            scope = "world_timeline",
            index_markdown = compact_index,
            dossier_markdown = collectDossier({ "locations", "terms" }, false, true),
        },
    }
end

-- Apply Stage 2 Wiki-analyzed outputs into the Wiki canonical pages and state.analyzed
function M.applyWikiAnalysisResult(wiki_dir, state, result, opts)
    opts = opts or {}
    if type(state) ~= "table" or type(result) ~= "table" then
        return { merges = 0, characters = 0, locations = 0, terms = 0, timeline = 0, arcs = 0 }
    end

    local story_id = opts.story_id
    local scope = opts.scope or "all"
    local is_edited_fn = opts.is_edited_fn
    local is_blocked_fn = opts.is_blocked_fn

    local merges_done = 0
    local merge_notes = {}
    local dirty_pages = {}

    -- 1. Execute Wiki lint merges on note pages first
    local merges = result.merges or result.lint_merges
    if type(merges) == "table" then
        for _, m in ipairs(merges) do
            if type(m) == "table" then
                local cat = resolveCategory(m.category or m.type)
                local bucket = state.notes and state.notes[cat]
                if bucket then
                    local primary = M.findNoteRecord(bucket, m.primary, story_id)
                    local duplicate = M.findNoteRecord(bucket, m.duplicate, story_id)
                    if primary and duplicate and primary ~= duplicate then
                        addAlias(primary, duplicate.name, duplicate.visible_from)
                        for _, al in ipairs(duplicate.aliases or {}) do
                            local gate = duplicate.alias_visible_from and duplicate.alias_visible_from[al] or duplicate.visible_from
                            addAlias(primary, al, gate)
                        end
                        if duplicate.visible_from and primary.visible_from then
                            local dp = tonumber(duplicate.visible_from.page_hint) or 999999
                            local pp = tonumber(primary.visible_from.page_hint) or 999999
                            if dp < pp then primary.visible_from = copyTable(duplicate.visible_from) end
                        end
                        primary.facts = primary.facts or {}
                        for _, ft in ipairs(duplicate.facts or {}) do
                            table.insert(primary.facts, copyTable(ft))
                        end
                        sortChrono(primary.facts)
                        mergeLinks(primary, duplicate.links, duplicate.visible_from)
                        primary.evidence = primary.evidence or {}
                        for _, ev in ipairs(duplicate.evidence or {}) do
                            table.insert(primary.evidence, ev)
                        end
                        bucket[duplicate.slug] = nil
                        if wiki_dir then
                            WikiStore.deleteEntityPage(wiki_dir, cat, duplicate.slug)
                        end
                        dirty_pages[cat .. ":" .. primary.slug] = { category = cat, rec = primary }
                        merges_done = merges_done + 1
                        table.insert(merge_notes, string.format("Merged '%s' -> '%s' (%s)",
                            tostring(duplicate.name), tostring(primary.name), tostring(m.reason or "duplicate")))
                    end
                end
            end
        end
    end

    -- Helper: synthesize a single X-Ray entity from AI Stage-2 analysis + backing Wiki note coordinates
    local function buildAnalyzedCategory(cat, ai_items)
        if type(ai_items) ~= "table" then return nil end
        state.notes[cat] = state.notes[cat] or {}
        local bucket = state.notes[cat]
        local out = {}
        local seen = {}

        -- Preserve entries from other stories when running in Anthology mode
        if story_id then
            for _, existing in ipairs((state.analyzed and state.analyzed[cat]) or {}) do
                if existing.story_id and existing.story_id ~= story_id then
                    table.insert(out, existing)
                end
            end
        end

        for _, item in ipairs(ai_items) do
            if type(item) == "table" then
                local name = trimStr(item.name or item.term or "")
                if name ~= "" and not seen[normKey(name)]
                    and not (is_blocked_fn and is_blocked_fn(cat, name, story_id)) then
                    seen[normKey(name)] = true
                    local note = M.findNoteRecord(bucket, name, story_id)
                    local user_edited = is_edited_fn and is_edited_fn(cat, name, story_id)

                    local desc = trimStr(item.description or item.summary or item.definition or item.biography or "")
                    if user_edited and note and note.summary and note.summary ~= "" then
                        desc = note.summary
                    end

                    local visible_from = (note and note.visible_from and copyTable(note.visible_from)) or {
                        chapter_index = tonumber(item.first_chapter) or 1,
                        page_hint = tonumber(item.first_page or item.page) or 1,
                    }

                    -- Build temporal states from the backing Wiki note's chronological facts.
                    -- Each state carries a rich cumulative description; the latest state receives
                    -- the synthesized Stage-2 profile so spoiler-gated views are detailed, not terse.
                    local states = {}
                    if note and type(note.facts) == "table" and #note.facts > 0 then
                        for f_i, ft in ipairs(note.facts) do
                            local st_desc = ft.description or ft.fact or desc
                            if f_i == #note.facts and desc ~= "" and (#desc > #(st_desc or "") or #note.facts == 1) then
                                st_desc = desc
                            end
                            table.insert(states, {
                                chunk_id = ft.chunk_id,
                                chapter_index = ft.chapter_index or 1,
                                chapter_title = ft.chapter_title or "Chunk",
                                page_hint = ft.page_hint or 1,
                                chapter_pct = ft.chapter_pct or 0.0,
                                ch_start_page = ft.ch_start_page or ft.page_hint or 1,
                                ch_end_page = ft.ch_end_page or ft.page_hint or 1,
                                role = ft.role or item.role or (note and note.role),
                                status = ft.status or item.status or (note and note.status),
                                description = st_desc,
                                evidence = ft.evidence,
                            })
                        end
                    end
                    -- If AI Stage 2 provided explicit evolution states, append/refine them
                    if type(item.states) == "table" and #item.states > 0 then
                        for _, st in ipairs(item.states) do
                            if type(st) == "table" and trimStr(st.description or "") ~= "" then
                                table.insert(states, {
                                    chapter_index = tonumber(st.chapter_index) or visible_from.chapter_index or 1,
                                    chapter_title = trimStr(st.chapter_title or ""),
                                    page_hint = tonumber(st.page_hint or st.page) or visible_from.page_hint or 1,
                                    role = trimStr(st.role or item.role or ""),
                                    status = trimStr(st.status or item.status or ""),
                                    description = trimStr(st.description),
                                })
                            end
                        end
                    end
                    sortChrono(states)

                    local slug = (note and note.slug) or WikiStore.slugify(name, story_id)
                    local entry = {
                        id = (note and note.id) or (cat:sub(1, 4) .. "_" .. slug),
                        name = name,
                        wiki_slug = slug,
                        aliases = copyTable((note and note.aliases) or {}),
                        alias_visible_from = copyTable((note and note.alias_visible_from) or {}),
                        visible_from = visible_from,
                        states = states,
                        links = copyTable((note and note.links) or {}),
                        story_id = (note and note.story_id) or story_id,
                        story_title = (note and note.story_title) or opts.story_title,
                        source = "llm_wiki",
                    }

                    for _, al in ipairs(item.aliases or {}) do
                        addAlias(entry, al, visible_from)
                    end
                    mergeLinks(entry, item.links or item.related, visible_from)

                    if cat == "characters" then
                        entry.role = trimStr(item.role or (note and note.role) or "Character")
                        entry.status = trimStr(item.status or (note and note.status) or "alive")
                        entry.description = desc
                    elseif cat == "historical_figures" then
                        entry.role = trimStr(item.role or (note and note.role) or "Historical Figure")
                        entry.era = trimStr(item.era or (note and note.era) or "")
                        entry.biography = desc
                        entry.description = desc
                    elseif cat == "locations" then
                        entry.description = desc
                    elseif cat == "terms" then
                        entry.definition = desc
                        entry.description = desc
                    end

                    -- Sync refined summary & links back to the Wiki Markdown page
                    if note and not user_edited then
                        if desc ~= "" then note.summary = desc end
                        if entry.role and entry.role ~= "" then note.role = entry.role end
                        if entry.status and entry.status ~= "" then note.status = entry.status end
                        note.aliases = copyTable(entry.aliases)
                        note.alias_visible_from = copyTable(entry.alias_visible_from)
                        note.links = copyTable(entry.links)
                        dirty_pages[cat .. ":" .. note.slug] = { category = cat, rec = note }
                    end

                    table.insert(out, entry)
                end
            end
        end

        for i, e in ipairs(out) do e.sort_order = i end
        return out
    end

    state.analyzed = state.analyzed or {}

    if scope == "all" or scope == "characters_plot" then
        local chars = buildAnalyzedCategory("characters", result.characters)
        if chars then state.analyzed.characters = chars end
        local hfs = buildAnalyzedCategory("historical_figures", result.historical_figures)
        if hfs then state.analyzed.historical_figures = hfs end

        if type(result.plot_arcs) == "table" then
            local arcs = {}
            if story_id then
                for _, a in ipairs(state.analyzed.plot_arcs or {}) do
                    if a.story_id and a.story_id ~= story_id then table.insert(arcs, a) end
                end
            end
            for _, arc in ipairs(result.plot_arcs) do
                if type(arc) == "table" and trimStr(arc.title or arc.name or "") ~= "" then
                    table.insert(arcs, {
                        title = trimStr(arc.title or arc.name),
                        summary = trimStr(arc.summary or arc.description or ""),
                        status = trimStr(arc.status or "ongoing"),
                        start_page = tonumber(arc.start_page),
                        end_page = tonumber(arc.end_page),
                        story_id = story_id,
                        key_entities = type(arc.key_entities) == "table" and arc.key_entities or {},
                    })
                end
            end
            state.analyzed.plot_arcs = arcs
        end
    end

    if scope == "all" or scope == "world_timeline" then
        local locs = buildAnalyzedCategory("locations", result.locations)
        if locs then state.analyzed.locations = locs end
        local terms = buildAnalyzedCategory("terms", result.terms)
        if terms then state.analyzed.terms = terms end

        local raw_tl = result.timeline or result.timeline_events
        if type(raw_tl) == "table" then
            local tl = {}
            if story_id then
                for _, ev in ipairs(state.analyzed.timeline or {}) do
                    if ev.story_id and ev.story_id ~= story_id then table.insert(tl, ev) end
                end
            end
            for _, ev in ipairs(raw_tl) do
                if type(ev) == "table" and trimStr(ev.event or ev.summary or "") ~= "" then
                    table.insert(tl, {
                        chapter = trimStr(ev.chapter or ""),
                        chapter_index = tonumber(ev.chapter_index),
                        page = tonumber(ev.page),
                        event = trimStr(ev.event or ev.summary),
                        story_id = story_id,
                        story_title = opts.story_title,
                    })
                end
            end
            sortChrono(tl)
            state.analyzed.timeline = tl
        end
    end

    if opts.mark_complete ~= false then
        state.last_analyzed_at = os.time()
        state.chunks_since_analysis = 0
    end

    if wiki_dir then
        WikiStore.ensureWikiScaffold(wiki_dir)
        for _, item in pairs(dirty_pages) do
            WikiStore.writeEntityPage(wiki_dir, item.category, item.rec)
        end
        WikiStore.writeTimelinePage(wiki_dir, state.analyzed.timeline or {})
        WikiStore.writePlotArcsPage(wiki_dir, state.analyzed.plot_arcs or {})
        WikiStore.writeIndex(wiki_dir, state)
        WikiStore.saveState(wiki_dir, state)
        local summary_line = string.format(
            "Scope=%s | Merges=%d | Chars=%d, Locs=%d, Terms=%d, Timeline=%d, Arcs=%d.%s",
            tostring(scope), merges_done,
            #(state.analyzed.characters or {}),
            #(state.analyzed.locations or {}),
            #(state.analyzed.terms or {}),
            #(state.analyzed.timeline or {}),
            #(state.analyzed.plot_arcs or {}),
            (#merge_notes > 0) and ("\n- " .. table.concat(merge_notes, "\n- ")) or ""
        )
        WikiStore.appendLog(wiki_dir, "analyze_wiki", tostring(scope), summary_line)
    end

    return {
        merges = merges_done,
        characters = #(state.analyzed.characters or {}),
        locations = #(state.analyzed.locations or {}),
        terms = #(state.analyzed.terms or {}),
        timeline = #(state.analyzed.timeline or {}),
        arcs = #(state.analyzed.plot_arcs or {}),
    }
end

-- Publish Stage 2 analyzed outputs into XRayPlugin and xray_cache.lua
function M.publishAnalyzedXRay(plugin, state, opts)
    opts = opts or {}
    if not plugin or type(state) ~= "table" or type(state.analyzed) ~= "table" then return false end

    local prev_edits = plugin.collectEditedEntries and plugin:collectEditedEntries() or nil

    local function mergePreservingPrior(existing_list, analyzed_list, category)
        local out = {}
        local by_key = {}
        local function kOf(item)
            return normKey(item.name) .. "::" .. tostring(item.story_id or "")
        end
        for _, item in ipairs(analyzed_list or {}) do
            local cloned = copyTable(item)
            by_key[kOf(cloned)] = cloned
            table.insert(out, cloned)
        end
        for _, old in ipairs(existing_list or {}) do
            local k = kOf(old)
            local matched = by_key[k]
            if matched then
                if old.user_edits then matched.user_edits = copyTable(old.user_edits) end
                if old.name_choices then matched.name_choices = copyTable(old.name_choices) end
                if old.source == "series_prior" and not matched.source_book then
                    matched.source_book = old.source_book
                end
            elseif old.source == "series_prior" or old.source == "manual" then
                table.insert(out, old)
                by_key[k] = old
            end
        end
        if plugin.filterDeletedItems then
            out = plugin:filterDeletedItems(out, category)
        end
        if plugin.deduplicateByName then
            out = plugin:deduplicateByName(out, "name", "wiki_publish")
        end
        return out
    end

    plugin.characters = mergePreservingPrior(plugin.characters, state.analyzed.characters, "characters")
    plugin.historical_figures = mergePreservingPrior(plugin.historical_figures, state.analyzed.historical_figures, "historical_figures")
    plugin.locations = mergePreservingPrior(plugin.locations, state.analyzed.locations, "locations")
    plugin.terms = mergePreservingPrior(plugin.terms, state.analyzed.terms, "terms")
    if #plugin.terms > 0 then plugin.terms_fetched = true end

    plugin.timeline = copyTable(state.analyzed.timeline or {})
    if plugin.sortTimelineByTOC and #plugin.timeline > 1 then
        plugin:sortTimelineByTOC(plugin.timeline)
    end

    if prev_edits and plugin.carryEditsOver then
        plugin:carryEditsOver(prev_edits)
    end
    if plugin.applyNameChoices then
        pcall(function() plugin:applyNameChoices() end)
    end
    if plugin.applyTimelineChoices then
        pcall(function() plugin:applyTimelineChoices() end)
    end

    plugin.book_data = plugin.book_data or {}
    plugin.book_data.characters = plugin.characters
    plugin.book_data.historical_figures = plugin.historical_figures
    plugin.book_data.locations = plugin.locations
    plugin.book_data.terms = plugin.terms
    plugin.book_data.timeline = plugin.timeline
    plugin.book_data.story_arcs = copyTable(state.analyzed.plot_arcs or {})
    plugin.book_data.wiki_meta = {
        schema_version = WikiStore.WIKI_SCHEMA_VERSION,
        updated_at = state.updated_at or os.time(),
        last_analyzed_at = state.last_analyzed_at,
        chunks_built = #(state.chunk_summaries or {}),
    }

    if not opts.skip_save and plugin.saveCurrentBookCache then
        plugin:saveCurrentBookCache(plugin.book_data)
    end
    return true
end

-- Local Wiki lookup for single-word in-text queries (respects spoiler ceiling & story_id)
function M.lookupInWiki(state, query, opts)
    opts = opts or {}
    if type(state) ~= "table" then return nil end
    local qk = normKey(query or "")
    if qk == "" then return nil end

    local story_id = opts.story_id
    local max_page = opts.max_page

    local function allowed(item)
        if story_id and item.story_id and item.story_id ~= "" and item.story_id ~= story_id then
            return false
        end
        if max_page and type(item.visible_from) == "table" and item.visible_from.page_hint then
            if tonumber(item.visible_from.page_hint) > max_page then
                return false
            end
        end
        return true
    end

    local function matchItem(item)
        if normKey(item.name) == qk then return true end
        for _, al in ipairs(item.aliases or {}) do
            if normKey(al) == qk then
                local gate = item.alias_visible_from and item.alias_visible_from[al]
                if not max_page or not gate or not gate.page_hint or tonumber(gate.page_hint) <= max_page then
                    return true
                end
            end
        end
        return false
    end

    -- 1. Prefer Stage 2 analyzed outputs
    for _, cat in ipairs(CATEGORY_LIST) do
        for _, item in ipairs((state.analyzed and state.analyzed[cat]) or {}) do
            if allowed(item) and matchItem(item) then
                return { category = cat, item = copyTable(item) }
            end
        end
    end

    -- 2. Fallback to Stage 1 raw Wiki notes
    for _, cat in ipairs(CATEGORY_LIST) do
        for _, rec in pairs((state.notes and state.notes[cat]) or {}) do
            if allowed(rec) and matchItem(rec) then
                return {
                    category = cat,
                    item = {
                        name = rec.name,
                        role = rec.role,
                        status = rec.status,
                        aliases = copyTable(rec.aliases or {}),
                        description = rec.summary or "",
                        definition = (cat == "terms") and (rec.summary or "") or nil,
                        biography = (cat == "historical_figures") and (rec.summary or "") or nil,
                        visible_from = copyTable(rec.visible_from),
                        links = copyTable(rec.links or {}),
                        source = "llm_wiki",
                    }
                }
            end
        end
    end

    return nil
end

return M
