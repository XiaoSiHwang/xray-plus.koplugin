--[[
    xray_wiki_engine.lua
    Pure Wiki-First two-stage AI analysis engine for KOReader X-Ray:
      Stage 1 (Build Wiki):
        Adaptive semantic chunking -> local index.md + matched Wiki page retrieval ->
        LLM builds/updates ONLY the Markdown LLM-Wiki in .sdr/xray_wiki/.
      Stage 2 (Analyze from Wiki):
        LLM reads ONLY the compiled LLM-Wiki (index.md + Wiki pages, never raw book text) ->
        deduplicates, resolves contradictions, and generates Characters, Historical Figures,
        Plot Arcs, Timeline, Locations, and Terms -> publishes deterministically to xray_cache.lua.
--]]

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local UIManager = require("ui/uimanager")
local utils = require(plugin_path .. "xray_utils")
local conductor = require(plugin_path .. "xray_conductor")
local WikiChunker = require(plugin_path .. "xray_wiki_chunker")
local WikiStore = require(plugin_path .. "xray_wiki_store")
local WikiCompiler = require(plugin_path .. "xray_wiki_compiler")
local WikiTools = require(plugin_path .. "xray_wiki_tools")

local M = {}

local DEFAULT_ANALYZE_INTERVAL = 20
local REQUEST_TIMEOUT_SECONDS = 300
local DEFAULT_CONCURRENCY = 3
local MIN_CONCURRENCY = 1
local MAX_CONCURRENCY = 16
local _temp_file_seq = 0

local function resolveBookMeta(self)
    local props = (self.ui and self.ui.document and self.ui.document.getProps and self.ui.document:getProps()) or {}
    local title = utils:sanitizeMetadata(props.title or (self.book_data and self.book_data.title) or "Unknown")
    local author = utils:sanitizeMetadata(props.authors or props.author or (self.book_data and self.book_data.author) or "Unknown")
    return {
        title = title,
        author = author,
        book_type = self.book_type or (self.book_data and self.book_data.book_type) or "auto",
    }
end

local function makeTempResultFile(tag)
    local DataStorage = require("datastorage")
    local dir = DataStorage:getSettingsDir() .. "/xray"
    _temp_file_seq = _temp_file_seq + 1
    return string.format("%s/bg_wiki_%s_%d_%d_%d.json", dir, tostring(tag or "req"), os.time(), _temp_file_seq, math.random(1000, 9999))
end

local function clampConcurrency(val)
    local n = tonumber(val)
    if not n then return DEFAULT_CONCURRENCY end
    n = math.floor(n)
    if n < MIN_CONCURRENCY then return MIN_CONCURRENCY end
    if n > MAX_CONCURRENCY then return MAX_CONCURRENCY end
    return n
end

local function isRateLimitError(err)
    local s = tostring(err or ""):lower()
    return s:find("429", 1, true) ~= nil
        or s:find("rate limit", 1, true) ~= nil
        or s:find("too many requests", 1, true) ~= nil
        or s:find("quota", 1, true) ~= nil
        or s:find("503", 1, true) ~= nil
        or s:find("overloaded", 1, true) ~= nil
end

M.DEFAULT_WIKI_CONCURRENCY = DEFAULT_CONCURRENCY
M.MIN_WIKI_CONCURRENCY = MIN_CONCURRENCY
M.MAX_WIKI_CONCURRENCY = MAX_CONCURRENCY

function M:getWikiConcurrency(ignore_low_memory)
    local configured = self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.llm_wiki_concurrency
    local n = clampConcurrency(configured)
    if not ignore_low_memory and utils.isLowMemory and utils:isLowMemory() then
        return 1
    end
    return n
end

function M:getBookWikiDir()
    local book_path = self.ui and self.ui.document and self.ui.document.file
    if not book_path or book_path == "" then return nil end
    return WikiStore.getWikiDir(book_path)
end

function M:getWikiStats()
    local wiki_dir = self:getBookWikiDir()
    return WikiStore.getWikiStats(wiki_dir)
end

function M:lookupWordInLocalWiki(query)
    local wiki_dir = self:getBookWikiDir()
    if not wiki_dir then return nil end
    local stats = WikiStore.getWikiStats(wiki_dir)
    if not stats.exists then return nil end
    local state = WikiStore.loadState(wiki_dir)
    local spoiler_setting = self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.spoiler_setting or "spoiler_free"
    local max_page = nil
    if spoiler_setting ~= "full_book" then
        max_page = self.getCurrentDocPage and self:getCurrentDocPage()
            or (self.ui and self.ui.getCurrentPage and self.ui:getCurrentPage())
            or nil
    end
    local story_id = nil
    if self.isAnthologyMode and self:isAnthologyMode() then
        local st = self.getCurrentStory and self:getCurrentStory()
        story_id = st and st.story_id
    end
    return WikiCompiler.lookupInWiki(state, query, {
        story_id = story_id,
        max_page = max_page,
    })
end

function M:releaseWikiMemory()
    self._wiki_active_slugs = nil
    self._wiki_queue = nil
    self._wiki_current_chunk = nil
end

function M:cancelWikiScan(reason)
    self._wiki_scan_cancelled = true
    if self._wiki_poll_timer then
        local timer_fn = self._wiki_poll_timer
        self._wiki_poll_timer = nil
        pcall(function() UIManager:unschedule(timer_fn) end)
    end
    local done_cb = self._wiki_slot_done
    self._wiki_slot_done = nil
    if type(done_cb) == "function" then
        pcall(done_cb)
    end
    local cancelled_pids = {}
    if type(self._wiki_active_children) == "table" then
        for _, child in ipairs(self._wiki_active_children) do
            if child.pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
                cancelled_pids[child.pid] = true
                pcall(function() self.ai_helper:cancelAsyncChild(child.pid) end)
            end
            if child.result_file then
                pcall(os.remove, child.result_file)
                pcall(os.remove, child.result_file .. ".progress")
            end
        end
    end
    if self._wiki_active_pid and not cancelled_pids[self._wiki_active_pid] and self.ai_helper and self.ai_helper.cancelAsyncChild then
        pcall(function() self.ai_helper:cancelAsyncChild(self._wiki_active_pid) end)
    end
    if self._wiki_active_result_file then
        pcall(os.remove, self._wiki_active_result_file)
        pcall(os.remove, self._wiki_active_result_file .. ".progress")
    end
    self._wiki_active_children = nil
    self._wiki_active_pid = nil
    self._wiki_active_result_file = nil
    self.is_wiki_scan_active = false
    self.is_sequential_scan_active = false
    self.active_sequential_status = nil
    self:releaseWikiMemory()
    if reason and self.log then
        self:log("XRayWiki: Pipeline cancelled (" .. tostring(reason) .. ")")
    end
end

-- Dispatch 1..N async AI requests in parallel inside a single Conductor slot.
-- Returns an ordered results array matching wave_tasks[1..N]: { ok, data, err, err_code }.
function M:_dispatchWikiWave(wave_tasks, task_opts, on_wave_done)
    task_opts = task_opts or {}
    if self.destroyed or self._wiki_scan_cancelled then
        local cancelled = {}
        for i = 1, #wave_tasks do
            cancelled[i] = { ok = false, data = nil, err = "cancelled", err_code = "cancelled" }
        end
        on_wave_done(cancelled)
        return
    end
    if not self.ai_helper or not self.ai_helper.makeRequestAsync then
        local unavailable = {}
        for i = 1, #wave_tasks do
            unavailable[i] = { ok = false, data = nil, err = "AI helper unavailable", err_code = "error_unavailable" }
        end
        on_wave_done(unavailable)
        return
    end
    if #wave_tasks == 0 then
        on_wave_done({})
        return
    end

    local doc = self.ui and self.ui.document
    local retries = 0
    local use_concurrent = (#wave_tasks > 1) or (task_opts.force_concurrent == true)

    local function cleanupChildFiles(rf)
        if not rf then return end
        pcall(os.remove, rf)
        pcall(os.remove, rf .. ".progress")
    end

    local function syncActiveTracking(items)
        local active = {}
        for _, item in ipairs(items) do
            if not item.done and item.pid then
                table.insert(active, { pid = item.pid, result_file = item.result_file })
            end
        end
        if #active > 0 then
            self._wiki_active_children = active
            self._wiki_active_pid = active[1].pid
            self._wiki_active_result_file = active[1].result_file
        else
            self._wiki_active_children = nil
            self._wiki_active_pid = nil
            self._wiki_active_result_file = nil
        end
    end

    local function launch()
        if self.destroyed or self._wiki_scan_cancelled or (doc and self.ui and self.ui.document ~= doc) then
            local cancelled = {}
            for i = 1, #wave_tasks do
                cancelled[i] = { ok = false, data = nil, err = "cancelled", err_code = "cancelled" }
            end
            on_wave_done(cancelled)
            return
        end

        conductor.runSlot(self, {
            task = task_opts.task or "wiki_build",
            priority = task_opts.is_manual and "foreground" or "idle_bg",
            dedupe_key = (not task_opts.is_manual) and ("xray:" .. tostring(task_opts.task or "wiki_build")) or nil,
            lease_s = 120,
            subprocess = true,
            document = doc,
            run = function(slot_done)
                if self.destroyed or self._wiki_scan_cancelled or (doc and self.ui and self.ui.document ~= doc) then
                    slot_done()
                    local cancelled = {}
                    for i = 1, #wave_tasks do
                        cancelled[i] = { ok = false, data = nil, err = "cancelled", err_code = "cancelled" }
                    end
                    on_wave_done(cancelled)
                    return
                end
                self._wiki_slot_done = slot_done

                local function releaseSlot()
                    local cb = self._wiki_slot_done
                    self._wiki_slot_done = nil
                    if type(cb) == "function" then pcall(cb) end
                end

                local items = {}
                local started_count = 0
                local busy_count = 0
                local now_t = os.time()

                for i, task in ipairs(wave_tasks) do
                    local rf = makeTempResultFile(task.tag or task_opts.tag or ("wiki_" .. tostring(i)))
                    local call_opts = task.tool_opts
                    if use_concurrent then
                        local merged = { concurrent = true }
                        if type(call_opts) == "table" then
                            for k, v in pairs(call_opts) do merged[k] = v end
                        end
                        call_opts = merged
                    end

                    local pid, err_code, err_msg = self.ai_helper:makeRequestAsync(task.req_params, rf, call_opts)
                    if pid then
                        started_count = started_count + 1
                        items[i] = {
                            index = i,
                            pid = pid,
                            result_file = rf,
                            start_t = now_t,
                            done = false,
                        }
                    else
                        cleanupChildFiles(rf)
                        if err_code == "error_busy" then
                            busy_count = busy_count + 1
                        end
                        items[i] = {
                            index = i,
                            pid = nil,
                            result_file = nil,
                            done = true,
                            ok = false,
                            data = nil,
                            err = err_msg or err_code or "Failed to launch AI request",
                            err_code = err_code,
                        }
                    end
                end

                if started_count == 0 then
                    releaseSlot()
                    if busy_count > 0 and retries < 12 then
                        retries = retries + 1
                        UIManager:scheduleIn(2, launch)
                        return
                    end
                    on_wave_done(items)
                    return
                end

                syncActiveTracking(items)

                local poll
                poll = function()
                    self._wiki_poll_timer = nil
                    if self.destroyed or self._wiki_scan_cancelled then
                        for _, item in ipairs(items) do
                            if not item.done then
                                if item.pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
                                    pcall(function() self.ai_helper:cancelAsyncChild(item.pid) end)
                                end
                                cleanupChildFiles(item.result_file)
                                item.done = true
                                item.ok = false
                                item.err = "cancelled"
                                item.err_code = "cancelled"
                            end
                        end
                        syncActiveTracking(items)
                        releaseSlot()
                        on_wave_done(items)
                        return
                    end

                    local pending = 0
                    local check_t = os.time()
                    for _, item in ipairs(items) do
                        if not item.done then
                            local data, p_err_code, p_err_msg = self.ai_helper:checkAsyncResult(item.result_file, item.pid)
                            if data == nil then
                                if (check_t - item.start_t) < REQUEST_TIMEOUT_SECONDS then
                                    pending = pending + 1
                                else
                                    if item.pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
                                        pcall(function() self.ai_helper:cancelAsyncChild(item.pid) end)
                                    end
                                    cleanupChildFiles(item.result_file)
                                    item.done = true
                                    item.ok = false
                                    item.err = "AI request timed out"
                                    item.err_code = "error_timeout"
                                end
                            else
                                cleanupChildFiles(item.result_file)
                                item.done = true
                                if type(data) == "table" then
                                    item.ok = true
                                    item.data = data
                                else
                                    item.ok = false
                                    item.err_code = p_err_code
                                    item.err = p_err_msg or p_err_code or "Invalid AI response"
                                end
                            end
                        end
                    end

                    syncActiveTracking(items)

                    if pending > 0 then
                        self._wiki_poll_timer = poll
                        UIManager:scheduleIn(1, poll)
                    else
                        releaseSlot()
                        on_wave_done(items)
                    end
                end

                self._wiki_poll_timer = poll
                UIManager:scheduleIn(1, poll)
            end,
            cancel = function()
                self:cancelWikiScan("conductor cancel")
            end,
            on_rejected = function(reason)
                local rejected = {}
                for i = 1, #wave_tasks do
                    rejected[i] = { ok = false, data = nil, err = "Conductor deferred: " .. tostring(reason), err_code = "error_deferred" }
                end
                on_wave_done(rejected)
            end,
        })
    end

    launch()
end

-- Dispatch one async AI request inside a Conductor slot with full timeout/cancel/cleanup hygiene.
function M:_dispatchWikiAIRequest(req_params, task_opts, on_done)
    task_opts = task_opts or {}
    self:_dispatchWikiWave({
        {
            req_params = req_params,
            tag = task_opts.tag or "wiki",
            tool_opts = task_opts.tool_opts,
        },
    }, task_opts, function(results)
        local r = results and results[1] or { ok = false, err = "Empty dispatch result" }
        on_done(r.ok == true, r.data, r.err)
    end)
end

-- STAGE 2: Analyze Characters, Plot Arcs, Timeline, Locations & Terms strictly from the built LLM-Wiki
function M:analyzeFromWiki(opts, on_done)
    opts = opts or {}
    local wiki_dir = opts.wiki_dir or self:getBookWikiDir()
    if not wiki_dir then
        if on_done then on_done(false, "No book open") end
        return
    end
    if not self.ai_helper or not self.ai_helper:hasApiKey() then
        if on_done then on_done(false, "API key missing") end
        return
    end

    local book_meta = resolveBookMeta(self)
    local state = opts.state or WikiStore.loadState(wiki_dir, book_meta)
    local spoiler_setting = self.ai_helper.settings and self.ai_helper.settings.spoiler_setting or "spoiler_free"
    local max_page = opts.max_page
    if not max_page and spoiler_setting ~= "full_book" and not opts.ignore_spoiler_ceiling then
        max_page = self.getCurrentDocPage and self:getCurrentDocPage()
            or (self.ui and self.ui.getCurrentPage and self.ui:getCurrentPage())
            or nil
    end
    local story_id = opts.story_id
    local story_title = opts.story_title
    if not story_id and self.isAnthologyMode and self:isAnthologyMode() then
        local st = self.getCurrentStory and self:getCurrentStory()
        story_id = st and st.story_id
        story_title = st and st.story_title
    end

    local batches = WikiCompiler.buildAnalysisBatches(wiki_dir, state, {
        story_id = story_id,
        max_page = max_page,
    })

    if #batches == 0 then
        if on_done then on_done(true, { merges = 0, characters = 0, locations = 0, terms = 0, timeline = 0, arcs = 0 }) end
        return
    end

    local reader_corrections = self.getReaderCorrections and self:getReaderCorrections(story_id) or ""
    local totals = { merges = 0, characters = 0, locations = 0, terms = 0, timeline = 0, arcs = 0, batches = #batches }
    local idx = 1

    local is_edited_fn = function(category, name, st_id)
        if not self.isEditedEntry then return false end
        local list = self[category]
        if type(list) ~= "table" then return false end
        local target_l = tostring(name or ""):lower()
        for _, item in ipairs(list) do
            if tostring(item.name or ""):lower() == target_l
                and (not st_id or not item.story_id or item.story_id == st_id) then
                return self:isEditedEntry(item)
            end
        end
        return false
    end

    local is_blocked_fn = function(category, name, st_id)
        if self.isBlockedByDeletion then
            return self:isBlockedByDeletion(category, name, st_id)
        end
        return false
    end

    local stage2_concurrency = math.min(#batches, math.max(1, self:getWikiConcurrency()))

    local function runWave()
        if self.destroyed or self._wiki_scan_cancelled then
            if on_done then on_done(false, "cancelled") end
            return
        end
        if idx > #batches then
            WikiCompiler.publishAnalyzedXRay(self, state, { skip_save = opts.skip_save })
            collectgarbage("step", 200)
            if on_done then on_done(true, totals) end
            return
        end

        local wave_end = math.min(#batches, idx + stage2_concurrency - 1)
        local wave_batches = {}
        local wave_tasks = {}
        local builder = self.ai_helper.buildWikiAnalyzePrompt or self.ai_helper.buildWikiSynthesisPrompt

        for b_idx = idx, wave_end do
            local batch = batches[b_idx]
            local tool_runner = WikiTools.createExecutor(wiki_dir, state, {
                story_id = story_id,
                max_page = max_page,
            })

            local prompt, p_err, _, sys_prompt = builder(
                self.ai_helper,
                book_meta.title,
                book_meta.author,
                {
                    book_type = book_meta.book_type,
                    scope = batch.scope,
                    index_markdown = batch.index_markdown,
                    -- Start lean with index.md; AI actively calls read_wiki_pages / search_wiki / read_chunk_notes / read_raw_events
                    dossier_markdown = "Use your Wiki tools (read_wiki_pages, search_wiki, read_chunk_notes, read_raw_events) to inspect the full Wiki pages before producing your final JSON.",
                    reader_corrections = reader_corrections,
                }
            )
            if not prompt then
                if on_done then on_done(false, p_err or "Failed to build Wiki analysis prompt") end
                return
            end

            -- Stage 2 runs on Primary model with native Tool Calling + streaming + cacheable static system prompt
            local req_params, r_err = self.ai_helper:buildComprehensiveRequest(nil, nil, nil, prompt, {
                prefer_secondary = false,
                prefer_stream = true,
                wiki_tools = true,
                system_prompt = sys_prompt,
            })
            if not req_params then
                if on_done then on_done(false, r_err or "Failed to build Wiki analysis request") end
                return
            end

            table.insert(wave_batches, { batch = batch, batch_idx = b_idx })
            table.insert(wave_tasks, {
                req_params = req_params,
                tag = "analyze_" .. tostring(b_idx),
                tool_opts = {
                    executor = tool_runner.execute,
                    max_turns = 8,
                },
            })
        end

        if #wave_tasks > 1 then
            self.active_sequential_status = string.format("Stage 2/2: Analyzing from Wiki with Tools (%d-%d/%d, %dx parallel)...",
                idx, wave_end, #batches, #wave_tasks)
            if self.log then
                self:log(string.format("XRayWiki: Stage 2 parallel tool-driven Wiki analysis batches %d-%d/%d",
                    idx, wave_end, #batches))
            end
        else
            self.active_sequential_status = string.format("Stage 2/2: Analyzing from Wiki with Tools (%d/%d)...", idx, #batches)
            if self.log then
                self:log(string.format("XRayWiki: Stage 2 tool-driven Wiki analysis batch %d/%d (scope=%s)",
                    idx, #batches, tostring(wave_batches[1].batch.scope)))
            end
        end

        self:_dispatchWikiWave(wave_tasks, {
            task = "wiki_analyze_xray",
            tag = "analyze",
            is_manual = opts.is_manual ~= false,
        }, function(results)
            -- Apply all batch results strictly in batch index order
            for i, wb in ipairs(wave_batches) do
                local r = results[i]
                if not r or not r.ok then
                    local err = (r and r.err) or "Stage 2 batch failed"
                    if self.log then self:log("XRayWiki: Stage 2 analysis batch failed: " .. tostring(err)) end
                    if on_done then on_done(false, err) end
                    return
                end
                local res = WikiCompiler.applyWikiAnalysisResult(wiki_dir, state, r.data, {
                    story_id = story_id,
                    story_title = story_title,
                    scope = wb.batch.scope,
                    is_edited_fn = is_edited_fn,
                    is_blocked_fn = is_blocked_fn,
                    mark_complete = (wb.batch_idx == #batches),
                })
                totals.merges = totals.merges + (res.merges or 0)
                totals.characters = res.characters or totals.characters
                totals.locations = res.locations or totals.locations
                totals.terms = res.terms or totals.terms
                totals.timeline = res.timeline or totals.timeline
                totals.arcs = res.arcs or totals.arcs
            end

            idx = wave_end + 1
            if idx <= #batches then
                UIManager:scheduleIn(1, runWave)
            else
                runWave()
            end
        end)
    end

    runWave()
end

-- Unified Two-Stage Pipeline:
--   Stage 1: Chunk book -> build/update .sdr/xray_wiki/ Markdown knowledge base
--   Stage 2: Analyze Characters, Plot, Timeline, Locations, Terms strictly from the built Wiki -> publish to xray_cache.lua
function M:runWikiPipeline(opts)
    opts = opts or {}
    local on_progress = opts.on_progress
    local on_done = opts.on_done

    if not self.ui or not self.ui.document then
        if on_done then on_done(false, "No active document", 0) end
        return
    end
    if not self.ai_helper or not self.ai_helper:hasApiKey() then
        if on_done then on_done(false, "API key missing", 0) end
        return
    end

    local wiki_dir = self:getBookWikiDir()
    if not wiki_dir then
        if on_done then on_done(false, "Cannot resolve wiki directory", 0) end
        return
    end

    if opts.force_rescan then
        WikiStore.clearWiki(wiki_dir, true)
        self.chapters_fetched = {}
    end
    WikiStore.ensureWikiScaffold(wiki_dir)

    local settings = self.ai_helper.settings or {}
    local target_chars = tonumber(settings.llm_wiki_chunk_chars) or WikiChunker.DEFAULT_TARGET_CHARS
    local analyze_interval = math.max(1, tonumber(settings.llm_wiki_lint_interval) or DEFAULT_ANALYZE_INTERVAL)
    local prefer_secondary_build = (settings.llm_wiki_secondary_ingest == true)

    local chunks = WikiChunker.buildChunksFromDocument(self.ui, {
        target_chars = target_chars,
        chapter_analyzer = self.chapter_analyzer,
        plugin = self,
        target_chapters = opts.target_chapters,
        max_page = opts.max_page,
        start_page = opts.start_page,
    })

    if #chunks == 0 then
        if on_done then on_done(true, nil, 0) end
        return
    end

    local book_meta = resolveBookMeta(self)
    local manifest = WikiStore.loadManifest(wiki_dir)
    manifest.chunks = WikiChunker.buildChunkManifestEntries(chunks)
    WikiStore.saveManifest(wiki_dir, manifest)

    local state = WikiStore.loadState(wiki_dir, book_meta)
    state.title = book_meta.title
    state.author = book_meta.author
    state.book_type = book_meta.book_type

    -- Resume automatically: skip already-built chunks unless force_rescan
    local pending_queue = {}
    local already_done = 0
    for _, ch in ipairs(chunks) do
        if not opts.force_rescan and manifest.ingested and manifest.ingested[ch.chunk_id] then
            already_done = already_done + 1
            ch.text = nil
        else
            table.insert(pending_queue, ch)
        end
    end

    self._wiki_scan_cancelled = false
    self.is_wiki_scan_active = true
    self.is_sequential_scan_active = true
    self.active_sequential_is_manual = (opts.is_manual == true)
    self.active_sequential_total = #chunks
    self.active_sequential_completed = already_done
    self.active_sequential_total_chapters = #chunks
    self.active_sequential_completed_chapters = already_done
    self._wiki_queue = pending_queue
    self._wiki_active_slugs = {}

    local chunks_built = 0
    local last_analysis_totals = nil

    local function notifyProgress()
        if on_progress then
            on_progress(
                self.active_sequential_completed,
                self.active_sequential_total,
                self.active_sequential_completed_chapters,
                self.active_sequential_total_chapters
            )
        end
    end

    local function finish(success, err_msg)
        self.is_wiki_scan_active = false
        self.is_sequential_scan_active = false
        self.active_sequential_status = nil
        self:releaseWikiMemory()
        if success and (chunks_built > 0 or last_analysis_totals ~= nil) then
            if self.scanBookForEntities and settings.entity_footnotes_enabled == true then
                UIManager:scheduleIn(0.5, function()
                    if not self.destroyed and self.scanBookForEntities then
                        self:scanBookForEntities()
                    end
                end)
            end
        end
        if on_done then
            on_done(success, err_msg, chunks_built, last_analysis_totals)
        end
    end

    local is_blocked_fn = function(category, name, st_id)
        if self.isBlockedByDeletion then
            return self:isBlockedByDeletion(category, name, st_id)
        end
        return false
    end

    local effective_concurrency = self:getWikiConcurrency()

    local function processNextWave()
        if self.destroyed or self._wiki_scan_cancelled then
            finish(false, "Scan cancelled")
            return
        end

        if not self.active_sequential_is_manual and utils.isSilentNetworkAvailable and not utils:isSilentNetworkAvailable() then
            finish(false, "Network route unavailable")
            return
        end

        if utils.isLowMemory and utils:isLowMemory() then
            collectgarbage("collect")
            if utils:isLowMemory() then
                finish(false, "Device memory critically low")
                return
            end
            effective_concurrency = 1
        end

        if not pending_queue or #pending_queue == 0 then
            -- Stage 2: Analyze X-Ray from the compiled Wiki if new chunks were built or never analyzed yet
            local needs_analysis = (chunks_built > 0 and (state.chunks_since_analysis or 0) > 0)
                or (already_done > 0 and state.last_analyzed_at == nil)
            if needs_analysis then
                self:analyzeFromWiki({
                    wiki_dir = wiki_dir,
                    state = state,
                    is_manual = self.active_sequential_is_manual,
                    max_page = opts.max_page,
                    ignore_spoiler_ceiling = (opts.max_page == nil),
                }, function(ok, res_or_err)
                    if ok then
                        last_analysis_totals = res_or_err
                        finish(true)
                    else
                        finish(false, res_or_err or "Stage 2 Wiki analysis failed")
                    end
                end)
            else
                finish(true)
            end
            return
        end

        -- Pop up to effective_concurrency contiguous chunks within the SAME story boundary
        local wave_limit = math.max(1, math.min(effective_concurrency, #pending_queue))
        local wave_chunks = {}
        local first_story_id = pending_queue[1].story_id
        for _ = 1, wave_limit do
            local next_ch = pending_queue[1]
            if not next_ch then break end
            if #wave_chunks > 0 and next_ch.story_id ~= first_story_id then
                -- Never mix chunks from different anthology stories in the same wave
                break
            end
            table.insert(wave_chunks, table.remove(pending_queue, 1))
        end

        self._wiki_current_chunk = wave_chunks[1]
        local start_num = self.active_sequential_completed + 1
        local end_num = math.min(self.active_sequential_total, self.active_sequential_completed + #wave_chunks)
        if #wave_chunks > 1 then
            self.active_sequential_status = string.format("Stage 1/2: Building Wiki (%d-%d/%d, %dx parallel)...",
                start_num, end_num, self.active_sequential_total, #wave_chunks)
        else
            self.active_sequential_status = string.format("Stage 1/2: Building Wiki (%d/%d) — %s",
                start_num, self.active_sequential_total, tostring(wave_chunks[1].title or wave_chunks[1].chunk_id))
        end

        local builder = self.ai_helper.buildWikiBuildPrompt or self.ai_helper.buildWikiIngestPrompt
        local wave_tasks = {}

        for i, chunk in ipairs(wave_chunks) do
            local req_params = chunk._cached_req_params
            if not req_params then
                local ctx = WikiCompiler.selectBuildContext(
                    wiki_dir,
                    state,
                    chunk.text,
                    self._wiki_active_slugs,
                    {
                        story_id = chunk.story_id,
                        max_page = chunk.end_page,
                    }
                )

                local reader_corrections = self.getReaderCorrections and self:getReaderCorrections(chunk.story_id) or ""
                local prompt, p_err, _, sys_prompt = builder(
                    self.ai_helper,
                    book_meta.title,
                    book_meta.author,
                    {
                        book_type = book_meta.book_type,
                        chunk = chunk,
                        index_markdown = ctx.index_markdown,
                        relevant_pages_markdown = ctx.relevant_pages_markdown,
                        prev_chunk_summary = ctx.prev_chunk_summary,
                        reader_corrections = reader_corrections,
                    }
                )

                -- Immediately release chunk raw text from RAM before async wait (Kindle 256MB guard)
                chunk.text = nil
                chunk.overlap_prefix = nil

                if not prompt then
                    finish(false, p_err or "Failed to build Stage 1 Wiki prompt")
                    return
                end

                local r_err
                req_params, r_err = self.ai_helper:buildComprehensiveRequest(
                    nil, nil, nil, prompt,
                    {
                        prefer_secondary = prefer_secondary_build,
                        prefer_stream = true,
                        system_prompt = sys_prompt,
                    }
                )
                if not req_params then
                    finish(false, r_err or "Failed to build Stage 1 Wiki request")
                    return
                end
                chunk._cached_req_params = req_params
            end

            wave_tasks[i] = {
                req_params = req_params,
                tag = "build_" .. tostring(chunk.index or i),
            }
        end

        self:_dispatchWikiWave(wave_tasks, {
            task = self.active_sequential_is_manual and "wiki_build_manual" or "wiki_build_bg",
            tag = "build_wave",
            is_manual = self.active_sequential_is_manual,
        }, function(results)
            local retry_chunks = {}
            local saw_rate_limit = false
            local manifest_dirty = false
            local last_ok_chunk = nil

            -- Apply wave results strictly in ascending chunk.index order
            for i, chunk in ipairs(wave_chunks) do
                local r = results[i]
                if r and r.ok and type(r.data) == "table" then
                    chunk._cached_req_params = nil
                    chunk._retry_count = nil

                    -- Stage 1 updates ONLY .sdr/xray_wiki/ (does NOT mutate xray_cache.lua yet)
                    local applied = WikiCompiler.applyChunkWikiUpdate(wiki_dir, state, r.data, chunk, {
                        is_blocked_fn = is_blocked_fn,
                    })
                    self._wiki_active_slugs = applied.active_slugs or self._wiki_active_slugs or {}

                    manifest.ingested = manifest.ingested or {}
                    manifest.ingested[chunk.chunk_id] = {
                        at = os.time(),
                        start_page = chunk.start_page,
                        end_page = chunk.end_page,
                    }
                    manifest_dirty = true

                    self.chapters_fetched = self.chapters_fetched or {}
                    for _, ct in ipairs(chunk.chapter_titles or { chunk.title }) do
                        self.chapters_fetched[tostring(ct) .. "_" .. tostring(chunk.start_page or 1)] = true
                    end

                    chunks_built = chunks_built + 1
                    self.active_sequential_completed = self.active_sequential_completed + 1
                    self.active_sequential_completed_chapters = self.active_sequential_completed
                    last_ok_chunk = chunk
                else
                    local err = (r and r.err) or "Invalid AI response"
                    if err == "cancelled" then
                        for _, ch in ipairs(wave_chunks) do ch._cached_req_params = nil end
                        finish(false, "cancelled")
                        return
                    end
                    if isRateLimitError(err) then
                        saw_rate_limit = true
                    end
                    local attempt = chunk._retry_count or 0
                    if attempt < 2 then
                        chunk._retry_count = attempt + 1
                        table.insert(retry_chunks, chunk)
                        if self.log then
                            self:log(string.format("XRayWiki: Stage 1 chunk %s failed (%s). Queuing retry (%d/2)...",
                                tostring(chunk.chunk_id), tostring(err), chunk._retry_count))
                        end
                    else
                        chunk._cached_req_params = nil
                        if self.log then
                            self:log(string.format("XRayWiki: Stage 1 chunk %s failed after retries (%s). Advancing.",
                                tostring(chunk.chunk_id), tostring(err)))
                        end
                        self.active_sequential_completed = self.active_sequential_completed + 1
                        self.active_sequential_completed_chapters = self.active_sequential_completed
                    end
                end
            end

            if manifest_dirty then
                WikiStore.saveManifest(wiki_dir, manifest)
            end
            notifyProgress()
            collectgarbage("step", 200)

            -- Re-insert failed chunks at front of pending_queue preserving ascending order
            if #retry_chunks > 0 then
                for ri = #retry_chunks, 1, -1 do
                    table.insert(pending_queue, 1, retry_chunks[ri])
                end
                if saw_rate_limit and effective_concurrency > 1 then
                    effective_concurrency = math.max(1, math.floor(effective_concurrency / 2))
                    if self.log then
                        self:log(string.format("XRayWiki: Rate limit detected — stepping concurrency down to %d", effective_concurrency))
                    end
                end
                UIManager:scheduleIn(saw_rate_limit and 6 or 4, processNextWave)
                return
            end

            -- Periodic Stage 2 analysis every N chunks so readers see progressive Wiki-analyzed updates
            if last_ok_chunk and (state.chunks_since_analysis or 0) >= analyze_interval and #pending_queue > 0 then
                self:analyzeFromWiki({
                    wiki_dir = wiki_dir,
                    state = state,
                    is_manual = self.active_sequential_is_manual,
                    max_page = last_ok_chunk.end_page,
                    story_id = last_ok_chunk.story_id,
                    story_title = last_ok_chunk.story_title,
                    ignore_spoiler_ceiling = true,
                }, function(a_ok, a_res)
                    if a_ok then last_analysis_totals = a_res end
                    UIManager:scheduleIn(0.5, processNextWave)
                end)
            else
                UIManager:scheduleIn(0.5, processNextWave)
            end
        end)
    end

    if self.log then
        self:log(string.format("XRayWiki: Starting two-stage pipeline (%d chunks total, %d already built, %d pending; concurrency=%d, Stage 2 every %d chunks).",
            #chunks, already_done, #pending_queue, effective_concurrency, analyze_interval))
    end
    notifyProgress()
    processNextWave()
end

-- Interactive entry used by main menu Fetch/Update X-Ray Data
function M:runInteractiveWikiFetch(is_update)
    local InfoMessage = require("ui/widget/infomessage")
    if not self.ai_helper or not self.ai_helper:hasApiKey() then
        UIManager:show(InfoMessage:new{
            text = (self.loc and self.loc:t("wiki_err_no_api_key")) or "Please configure an AI API key first.",
            timeout = 4,
        })
        return
    end
    if self.is_wiki_scan_active or self.is_sequential_scan_active then
        UIManager:show(InfoMessage:new{
            text = (self.loc and self.loc:t("wiki_scan_already_running")) or "An X-Ray/Wiki scan is already running. Please wait for it to finish.",
            timeout = 4,
        })
        return
    end

    local spoiler_setting = self.ai_helper.settings and self.ai_helper.settings.spoiler_setting or "spoiler_free"
    local max_page = nil
    if spoiler_setting ~= "full_book" then
        max_page = self.getCurrentDocPage and self:getCurrentDocPage()
            or (self.ui and self.ui.getCurrentPage and self.ui:getCurrentPage())
            or nil
    end

    UIManager:show(InfoMessage:new{
        text = (self.loc and self.loc:t("wiki_fetch_started")) or "Stage 1/2: Building LLM-Wiki from book chunks, then analyzing X-Ray…",
        timeout = 3,
    })

    self:runWikiPipeline({
        is_manual = true,
        force_rescan = (is_update ~= true),
        max_page = max_page,
        on_done = function(ok, err_msg, chunks_built, totals)
            if ok then
                local fmt = (self.loc and self.loc:t("wiki_fetch_done")) or "LLM-Wiki build & analysis complete (%d new chunk(s))."
                local text = string.format(fmt, chunks_built or 0)
                if type(totals) == "table" then
                    text = text .. string.format("\n%s: %d | %s: %d | %s: %d | %s: %d",
                        (self.loc and self.loc:t("menu_characters")) or "Characters", totals.characters or 0,
                        (self.loc and self.loc:t("menu_locations")) or "Locations", totals.locations or 0,
                        (self.loc and self.loc:t("menu_terms")) or "Glossary", totals.terms or 0,
                        (self.loc and self.loc:t("menu_timeline")) or "Timeline", totals.timeline or 0)
                end
                UIManager:show(InfoMessage:new{ text = text, timeout = 5 })
            else
                local prefix = (self.loc and self.loc:t("wiki_fetch_failed")) or "LLM-Wiki analysis stopped: "
                UIManager:show(InfoMessage:new{
                    text = prefix .. tostring(err_msg or "unknown error"),
                    timeout = 5,
                })
            end
        end,
    })
end

-- Compatibility aliases
M.startWikiScan = M.runWikiPipeline
M.runWikiSynthesisAndLint = M.analyzeFromWiki

return M
