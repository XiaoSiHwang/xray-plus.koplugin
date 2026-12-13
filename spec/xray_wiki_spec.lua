-- spec/xray_wiki_spec.lua
-- Unit tests for the pure Wiki-First two-stage Karpathy LLM-Wiki pipeline:
--   Stage 1: Adaptive semantic chunking -> build/update .sdr/xray_wiki/ ONLY
--   Stage 2: Analyze Characters, Plot Arcs, Timeline, Locations & Terms strictly from the Wiki -> publish to xray_cache.lua
require("spec/spec_helper")

local WikiChunker = require("xray_wiki_chunker")
local WikiStore = require("xray_wiki_store")
local WikiCompiler = require("xray_wiki_compiler")
local WikiEngine = require("xray_wiki_engine")
local WikiUI = require("xray_wiki_ui")
local WikiTools = require("xray_wiki_tools")
local AIHelper = require("xray_aihelper")

local function makeTempDir(tag)
    local dir = string.format("/tmp/xray_wiki_test_%s_%d_%d", tostring(tag or "t"), os.time(), math.random(10000, 99999))
    os.execute("mkdir -p '" .. dir .. "'")
    return dir
end

local function makeWikiSubdirs(wiki_dir)
    os.execute("mkdir -p '" .. wiki_dir .. "/raw' '" .. wiki_dir .. "/wiki/characters' '" .. wiki_dir .. "/wiki/historical_figures' '" .. wiki_dir .. "/wiki/locations' '" .. wiki_dir .. "/wiki/terms' '" .. wiki_dir .. "/wiki/plot' '" .. wiki_dir .. "/wiki/chunks'")
end

local function cleanupDir(dir)
    if dir and dir:find("^/tmp/xray_wiki_test_") then
        os.execute("rm -rf '" .. dir .. "'")
    end
end

describe("Pure Wiki-First Two-Stage LLM-Wiki Pipeline", function()
    describe("xray_wiki_chunker (Adaptive Semantic Chunker)", function()
        it("merges short consecutive chapters into balanced chunks", function()
            local units = {
                { title = "Ch 1", toc_index = 1, page = 1, end_page = 3, text = string.rep("Alpha scene. ", 60) },
                { title = "Ch 2", toc_index = 2, page = 4, end_page = 6, text = string.rep("Beta scene. ", 60) },
                { title = "Ch 3", toc_index = 3, page = 7, end_page = 9, text = string.rep("Gamma scene. ", 60) },
            }
            local chunks = WikiChunker.assembleChunksFromUnits(units, {
                target_chars = 3000, min_chars = 1500, max_chars = 4000, overlap_chars = 120,
            })
            assert.are.equal(1, #chunks)
            assert.are.equal(1, chunks[1].start_page)
            assert.are.equal(9, chunks[1].end_page)
            assert.are.equal(3, #chunks[1].chapter_indices)
        end)

        it("losslessly splits oversized chapters on paragraph boundaries with UTF-8 safety", function()
            local para = "这是一段用于测试中文无损语义切块的段落，包含完整的角色与剧情线索。"
            local long_text = table.concat({
                string.rep(para, 15), string.rep(para, 15), string.rep(para, 15),
            }, "\n\n")
            local parts = WikiChunker.splitLongText(long_text, 1200, 150)
            assert.is_true(#parts >= 3)
            assert.are.equal("", parts[1].overlap_prefix)
            assert.is_true(#parts[2].overlap_prefix > 0)
            local total_chars = 0
            for _, p in ipairs(parts) do total_chars = total_chars + #p.text end
            assert.is_true(total_chars >= #long_text - 20)
        end)

        it("never merges chapters across Anthology story_id boundaries", function()
            local units = {
                { title = "Story A", toc_index = 1, page = 1, end_page = 5, story_id = "s1", text = string.rep("Holmes. ", 30) },
                { title = "Story B", toc_index = 2, page = 6, end_page = 10, story_id = "s2", text = string.rep("Watson. ", 30) },
            }
            local chunks = WikiChunker.assembleChunksFromUnits(units, { target_chars = 10000, max_chars = 15000 })
            assert.are.equal(2, #chunks)
            assert.are.equal("s1", chunks[1].story_id)
            assert.are.equal("s2", chunks[2].story_id)
        end)

        it("falls back to page windows when book has no TOC", function()
            local mock_ui = {
                document = { getPageCount = function() return 25 end, getToc = function() return {} end }
            }
            local mock_ca = {
                getTextFromPageRange = function(_, _, sp, ep)
                    return string.format("Pages %d-%d. ", sp, ep) .. string.rep("Narrative. ", 10)
                end,
            }
            local chunks = WikiChunker.buildChunksFromDocument(mock_ui, {
                chapter_analyzer = mock_ca, fallback_pages_per_chunk = 10, target_chars = 1000, max_chars = 1500,
            })
            assert.is_true(#chunks >= 1)
            assert.are.equal(1, chunks[1].start_page)
            assert.are.equal(25, chunks[#chunks].end_page)
        end)
    end)

    describe("xray_wiki_store (Karpathy Sidecar Storage)", function()
        local tmp_dir
        before_each(function()
            tmp_dir = makeTempDir("store")
            makeWikiSubdirs(tmp_dir)
        end)
        after_each(function() cleanupDir(tmp_dir) end)

        it("generates filesystem-safe slugs for ASCII, CJK, and Anthology namespaces", function()
            assert.are.equal("paul_atreides", WikiStore.slugify("Paul Atreides"))
            local cjk = WikiStore.slugify("罗辑")
            assert.is_truthy(cjk:match("^e_[0-9a-f]+$"))
            assert.are.equal(cjk, WikiStore.slugify("罗辑"))
            assert.are.equal("st1__paul_atreides", WikiStore.slugify("Paul Atreides", "st1"))
        end)

        it("persists Wiki notes, index.md, log.md and filters index by max_page/story_id", function()
            local state = WikiStore.newEmptyState({ title = "Dune", author = "Frank Herbert" })
            state.notes.characters.early = {
                slug = "early", name = "Early Hero", summary = "Visible early.",
                visible_from = { chapter_index = 1, page_hint = 5 }, story_id = "s1",
                facts = { { chapter_index = 1, chapter_title = "Ch 1", page_hint = 5, fact = "Arrived." } },
                links = { { name = "Arrakis", relation = "travels to", visible_from = { chapter_index = 1, page_hint = 5 } } },
            }
            state.notes.characters.late = {
                slug = "late", name = "Late Twist", summary = "Future spoiler.",
                visible_from = { chapter_index = 10, page_hint = 200 }, story_id = "s1",
            }
            assert.is_true(WikiStore.writeEntityPage(tmp_dir, "characters", state.notes.characters.early))
            local md = WikiStore.readEntityPage(tmp_dir, "characters", "early")
            assert.is_truthy(md:find("[[Arrakis]]", 1, true))
            assert.is_true(WikiStore.writeIndex(tmp_dir, state))
            assert.is_true(WikiStore.saveState(tmp_dir, state))
            assert.is_true(WikiStore.appendLog(tmp_dir, "build_chunk", "chunk_001", "Updated 1 page"))

            local filtered = WikiStore.renderIndexMarkdown(state, { story_id = "s1", max_page = 50 })
            assert.is_truthy(filtered:find("Early Hero", 1, true))
            assert.is_nil(filtered:find("Late Twist", 1, true))
            local stats = WikiStore.getWikiStats(tmp_dir)
            assert.is_true(stats.exists)
            assert.are.equal(2, stats.note_pages)
        end)
    end)

    describe("xray_wiki_compiler (Strict Stage 1 Build -> Stage 2 Analyze)", function()
        local tmp_dir
        before_each(function()
            tmp_dir = makeTempDir("compiler")
            makeWikiSubdirs(tmp_dir)
        end)
        after_each(function() cleanupDir(tmp_dir) end)

        it("Stage 1 writes ONLY to Wiki notes and selects matched pages via local routing", function()
            local state = WikiStore.newEmptyState({ title = "Dune" })
            WikiCompiler.applyChunkWikiUpdate(tmp_dir, state, {
                chunk_summary = "Paul trains on Caladan while Baron plots.",
                wiki_notes = {
                    { type = "characters", name = "Paul", page = 2, role = "Heir", summary = "Duke's son.", fact = "Trained in combat.", links = { { name = "Caladan", relation = "lives on" } } },
                    { type = "characters", name = "Baron", page = 5, role = "Rival", summary = "Harkonnen head.", fact = "Plots betrayal." },
                    { type = "locations", name = "Caladan", page = 2, summary = "Ocean world.", fact = "Seat of House Atreides." },
                },
                raw_events = {
                    { chapter = "Ch 1", chapter_index = 1, page = 2, event = "Paul passes the Gom Jabbar test." }
                },
            }, { chunk_id = "chunk_001", title = "Ch 1", chapter_indices = { 1 }, start_page = 1, end_page = 10 })

            -- Stage 1 must NOT populate state.analyzed yet
            assert.are.equal(0, #(state.analyzed.characters or {}))
            assert.are.equal(1, #(state.raw_events or {}))

            local ctx = WikiCompiler.selectBuildContext(tmp_dir, state, "Paul looks over the sea of Caladan.", {}, {})
            assert.is_truthy(ctx.index_markdown:find("Baron", 1, true))
            assert.is_truthy(ctx.relevant_pages_markdown:find("# Paul", 1, true))
            assert.is_truthy(ctx.relevant_pages_markdown:find("# Caladan", 1, true))
            assert.is_nil(ctx.relevant_pages_markdown:find("# Baron", 1, true))
        end)

        it("Stage 2 analyzes from Wiki to merge duplicates, protect manual edits, and publish X-Ray", function()
            local state = WikiStore.newEmptyState({ title = "Dune" })
            WikiCompiler.applyChunkWikiUpdate(tmp_dir, state, {
                chunk_summary = "Arrival on Arrakis.",
                wiki_notes = {
                    { type = "characters", name = "Paul Atreides", page = 1, role = "Heir", summary = "Son of Duke Leto.", fact = "Tested on Caladan." },
                    { type = "characters", name = "Usul", page = 20, role = "Leader", summary = "Fremen identity.", fact = "Joins the Fremen.", aliases = { "Muad'Dib" } },
                    { type = "characters", name = "Edited Hero", page = 3, role = "Guide", summary = "Reader custom profile.", fact = "Guides party." },
                    { type = "locations", name = "Arrakis", page = 10, summary = "Desert planet.", fact = "Source of spice." },
                    { type = "terms", name = "Spice", page = 10, summary = "Melange.", fact = "Enables space folding." },
                },
                raw_events = {
                    { chapter = "Ch 1", chapter_index = 1, page = 10, event = "House Atreides lands on Arrakis." }
                },
            }, { chunk_id = "chunk_001", title = "Ch 1", chapter_indices = { 1 }, start_page = 1, end_page = 25 })

            local res = WikiCompiler.applyWikiAnalysisResult(tmp_dir, state, {
                merges = {
                    { category = "characters", primary = "Paul Atreides", duplicate = "Usul", reason = "Same person" }
                },
                characters = {
                    { name = "Paul Atreides", role = "Protagonist", status = "alive", description = "Complete Wiki-analyzed arc of Paul.", links = { { name = "Arrakis", relation = "rules" } } },
                    { name = "Edited Hero", role = "Guide", status = "alive", description = "AI attempted overwrite." },
                },
                locations = {
                    { name = "Arrakis", description = "Harsh desert world and sole source of Spice." }
                },
                terms = {
                    { name = "Spice", description = "Life-extending substance vital for navigation." }
                },
                plot_arcs = {
                    { title = "Rise of Muad'Dib", status = "escalated", start_page = 1, end_page = 25, summary = "Survival and rebellion.", key_entities = { "Paul Atreides" } }
                },
                timeline = {
                    { chapter = "Ch 1", chapter_index = 1, page = 10, event = "House Atreides takes control of Arrakis." }
                },
            }, {
                is_edited_fn = function(_, name) return name == "Edited Hero" end,
            })

            assert.are.equal(1, res.merges)
            assert.are.equal(2, res.characters)
            assert.are.equal(1, res.arcs)
            assert.is_nil(state.notes.characters["usul"])

            local saved = nil
            local mock_plugin = {
                characters = {}, locations = {}, terms = {}, historical_figures = {}, timeline = {}, book_data = {},
                saveCurrentBookCache = function(_, data) saved = data end,
            }
            WikiCompiler.publishAnalyzedXRay(mock_plugin, state)
            assert.are.equal(2, #mock_plugin.characters)
            assert.are.equal("Complete Wiki-analyzed arc of Paul.", mock_plugin.characters[1].description)
            assert.is_true(#mock_plugin.characters[1].states >= 2)
            assert.are.equal("Arrakis", mock_plugin.characters[1].links[1].name)
            -- Reader-edited entry preserved
            assert.are.equal("Reader custom profile.", mock_plugin.characters[2].description)
            assert.are.equal(1, #mock_plugin.locations)
            assert.are.equal(1, #mock_plugin.terms)
            assert.are.equal(1, #mock_plugin.timeline)
            assert.are.equal("Rise of Muad'Dib", mock_plugin.book_data.story_arcs[1].title)
            assert.is_not_nil(saved)

            -- Local Wiki lookup resolves alias respecting spoiler ceiling
            local hit = WikiCompiler.lookupInWiki(state, "Muad'Dib", { max_page = 25 })
            assert.is_not_nil(hit)
            assert.are.equal("Paul Atreides", hit.item.name)
            local hidden = WikiCompiler.lookupInWiki(state, "Muad'Dib", { max_page = 5 })
            assert.is_nil(hidden)
        end)

        it("auto-splits Stage 2 analysis into 2 bounded batches for oversized books (>80 notes)", function()
            local state = WikiStore.newEmptyState({ title = "Epic" })
            for i = 1, 85 do
                local slug = "char_" .. tostring(i)
                state.notes.characters[slug] = {
                    slug = slug, name = "Character " .. tostring(i),
                    summary = "Note " .. tostring(i), visible_from = { chapter_index = 1, page_hint = i },
                }
            end
            local batches = WikiCompiler.buildAnalysisBatches(tmp_dir, state, {})
            assert.are.equal(2, #batches)
            assert.are.equal("characters_plot", batches[1].scope)
            assert.are.equal("world_timeline", batches[2].scope)
        end)
    end)

    describe("xray_aihelper Two-Stage Prompt Builders & Routing", function()
        it("builds Stage 1 and Stage 2 prompts with cacheable static system prompts and safe % handling", function()
            AIHelper.prompts = nil
            AIHelper.language = "en"
            local p1, _, _, s1 = AIHelper:buildWikiBuildPrompt("100% Pure", "Author", {
                book_type = "fiction",
                chunk = { chunk_id = "chunk_001", title = "Ch 1", start_page = 1, end_page = 10, text = "99% certainty." },
                index_markdown = "# Index",
                relevant_pages_markdown = "None",
            })
            assert.is_truthy(s1 and s1:find("STAGE 1", 1, true))
            assert.is_truthy(p1:find("99% certainty.", 1, true))

            local p2, _, _, s2 = AIHelper:buildWikiAnalyzePrompt("100% Pure", "Author", {
                book_type = "fiction",
                scope = "all",
                index_markdown = "# Index",
                dossier_markdown = "## Paul",
            })
            assert.is_truthy(s2 and s2:find("STAGE 2", 1, true))
            assert.is_truthy(p2:find("## Paul", 1, true))
        end)

        it("supports prefer_secondary, prefer_stream, and system_prompt in buildComprehensiveRequest", function()
            local orig_p, orig_s = AIHelper.providers, AIHelper.settings
            AIHelper.providers = {
                custom1 = { api_key = "k1", endpoint = "http://127.0.0.1:3425/v1/chat/completions", model = "group/kindle" },
                deepseek = { api_key = "k2", endpoint = "https://api.deepseek.com/chat/completions", model = "deepseek-flash" },
            }
            AIHelper.settings = {
                primary_ai = { provider = "custom1", model = "group/kindle" },
                secondary_ai = { provider = "deepseek", model = "deepseek-flash" },
            }
            local r1 = AIHelper:buildComprehensiveRequest(nil, nil, nil, "hi", {
                prefer_stream = true,
                system_prompt = "STATIC_CACHE_PREFIX",
            })
            assert.are.equal("custom1", r1[1].provider)
            assert.are.equal("openai", r1[1].stream_format)
            assert.is_truthy(r1[1].body:find("STATIC_CACHE_PREFIX", 1, true))

            local r2 = AIHelper:buildComprehensiveRequest(nil, nil, nil, "hi", { prefer_secondary = true })
            assert.are.equal("deepseek", r2[1].provider)
            AIHelper.providers, AIHelper.settings = orig_p, orig_s
        end)
    end)

    describe("xray_wiki_engine & xray_wiki_ui End-to-End", function()
        local tmp_book_dir, orig_schedule
        before_each(function()
            tmp_book_dir = makeTempDir("engine")
            makeWikiSubdirs(tmp_book_dir .. "/book.epub.sdr/xray_wiki")
            local UIManager = require("ui/uimanager")
            orig_schedule = UIManager.scheduleIn
            UIManager.scheduleIn = function(_, _, fn) if type(fn) == "function" then fn() end end
        end)
        after_each(function()
            require("ui/uimanager").scheduleIn = orig_schedule
            cleanupDir(tmp_book_dir)
        end)

        it("runs Stage 1 Build Wiki (without writing X-Ray yet) then Stage 2 Analyze from Wiki", function()
            local sequence = {}
            local cache_saves = 0
            local mock_plugin = createMockPlugin()
            for k, v in pairs(WikiEngine) do mock_plugin[k] = v end
            for k, v in pairs(WikiUI) do mock_plugin[k] = v end
            mock_plugin.ui.document.file = tmp_book_dir .. "/book.epub"
            mock_plugin.ui.document.getPageCount = function() return 20 end
            mock_plugin.ui.document.getToc = function()
                return { { title = "Chapter 1", page = 1 }, { title = "Chapter 2", page = 11 } }
            end
            mock_plugin.chapter_analyzer = {
                getTextFromPageRange = function(_, _, sp, ep)
                    return string.format("Pages %d-%d Alice investigates. ", sp, ep) .. string.rep("Details. ", 40)
                end,
            }
            mock_plugin.ai_helper = {
                hasApiKey = function() return true end,
                settings = { llm_wiki_chunk_chars = 800, llm_wiki_lint_interval = 5, spoiler_setting = "full_book" },
                buildWikiBuildPrompt = function(_, _, _, ctx)
                    table.insert(sequence, "stage1:" .. tostring(ctx.chunk.chunk_id))
                    return "BUILD_PROMPT"
                end,
                buildWikiAnalyzePrompt = function(_, _, _, ctx)
                    -- Verify Stage 1 did NOT publish to xray_cache before Stage 2 runs
                    assert.are.equal(0, cache_saves)
                    table.insert(sequence, "stage2:" .. tostring(ctx.scope))
                    return "ANALYZE_PROMPT"
                end,
                buildComprehensiveRequest = function(_, _, _, _, prompt)
                    return { { provider = "mock", prompt = prompt } }
                end,
                makeRequestAsync = function(_, req_params)
                    mock_plugin._last_prompt = req_params[1].prompt
                    return 4242
                end,
                checkAsyncResult = function()
                    if mock_plugin._last_prompt == "ANALYZE_PROMPT" then
                        return {
                            merges = {},
                            characters = {
                                { name = "Alice", role = "Lead Detective", status = "alive", description = "Wiki-analyzed Alice profile." }
                            },
                            locations = {
                                { name = "Harbor", description = "Misty dockside crime scene." }
                            },
                            terms = {
                                { name = "Cipher", description = "Encrypted ledger code." }
                            },
                            plot_arcs = {
                                { title = "Harbor Mystery", status = "ongoing", summary = "Unraveling the cipher." }
                            },
                            timeline = {
                                { chapter = "Chapter 1", chapter_index = 1, page = 2, event = "Alice finds the cipher at Harbor." }
                            },
                        }
                    end
                    return {
                        chunk_summary = "Alice visits the Harbor.",
                        wiki_notes = {
                            { type = "characters", name = "Alice", page = 2, role = "Detective", summary = "Investigator.", fact = "Found a cipher." },
                            { type = "locations", name = "Harbor", page = 2, summary = "Dockside.", fact = "Crime scene." },
                            { type = "terms", name = "Cipher", page = 2, summary = "Code.", fact = "Discovered in ledger." },
                        },
                        raw_events = {
                            { chapter = "Chapter 1", chapter_index = 1, page = 2, event = "Cipher found." }
                        },
                    }
                end,
                cancelAsyncChild = function() end,
            }
            mock_plugin.saveCurrentBookCache = function() cache_saves = cache_saves + 1 end

            local ok_res, built_cnt
            mock_plugin:runWikiPipeline({
                is_manual = true,
                on_done = function(ok, _, cnt) ok_res = ok; built_cnt = cnt end,
            })

            assert.is_true(ok_res)
            assert.is_true(built_cnt >= 1)
            assert.are.equal(1, cache_saves)
            assert.is_truthy(sequence[1]:find("^stage1:"))
            assert.is_truthy(sequence[#sequence]:find("^stage2:"))
            assert.are.equal("Wiki-analyzed Alice profile.", mock_plugin.characters[1].description)
            assert.are.equal("Harbor", mock_plugin.locations[1].name)
            assert.are.equal("Cipher", mock_plugin.terms[1].name)
            assert.are.equal("Harbor Mystery", mock_plugin.book_data.story_arcs[1].title)

            -- Resume skips already-built chunks
            local second_cnt = -1
            mock_plugin:runWikiPipeline({
                is_manual = true,
                on_done = function(_, _, cnt) second_cnt = cnt end,
            })
            assert.are.equal(0, second_cnt)
        end)

        it("builds streamlined 5-item Wiki settings menu and uses ButtonDialog for reset", function()
            local mock_plugin = createMockPlugin()
            for k, v in pairs(WikiEngine) do mock_plugin[k] = v end
            for k, v in pairs(WikiUI) do mock_plugin[k] = v end
            mock_plugin.ui.document.file = tmp_book_dir .. "/book.epub"
            mock_plugin.ai_helper = {
                settings = { llm_wiki_secondary_ingest = false, llm_wiki_concurrency = 3 },
                saveSettings = function(self, upd) for k, v in pairs(upd) do self.settings[k] = v end end,
            }
            local menu = mock_plugin:getWikiSettingsMenu()
            assert.are.equal(5, #menu)
            assert.are.equal("function", type(menu[1].text_func))
            assert.is_false(menu[2].checked_func())
            menu[2].callback()
            assert.is_true(mock_plugin.ai_helper.settings.llm_wiki_secondary_ingest)

            _G.ui_tracker.last_shown = nil
            mock_plugin:confirmResetBookWiki()
            assert.is_not_nil(_G.ui_tracker.last_shown)
            assert.are.equal("ButtonDialog", _G.ui_tracker.last_shown.type)
        end)
    end)

    describe("xray_wiki_tools & Multi-Turn Tool Calling Protocol", function()
        it("generates OpenAI, Anthropic, and Gemini tool schemas", function()
            local oai = WikiTools.getToolSchemas("openai")
            local ant = WikiTools.getToolSchemas("anthropic")
            local gem = WikiTools.getToolSchemas("gemini")
            assert.are.equal(5, #oai)
            assert.are.equal("function", oai[1].type)
            assert.are.equal(5, #ant)
            assert.is_not_nil(ant[1].input_schema)
            assert.are.equal(5, #gem[1].functionDeclarations)
        end)

        it("executes local Wiki tools while strictly enforcing max_page spoiler ceiling", function()
            local state = WikiStore.newEmptyState({ title = "三体", author = "刘慈欣" })
            state.notes.characters.ye = {
                slug = "ye", name = "叶文洁", role = "天体物理学家", status = "alive",
                aliases = { "小叶", "统帅" },
                alias_visible_from = {
                    ["小叶"] = { page_hint = 20 },
                    ["统帅"] = { page_hint = 250 },
                },
                visible_from = { chapter_index = 1, page_hint = 10 },
                summary = "红岸基地学者。",
                facts = {
                    { chapter_index = 1, chapter_title = "红岸", page_hint = 20, fact = "进入红岸基地。", description = "进入红岸基地工作。" },
                    { chapter_index = 15, chapter_title = "聚会", page_hint = 250, fact = "成为ETO统帅。", description = "秘密剧透：成为ETO统帅。" },
                },
            }
            state.chunk_summaries = {
                { chunk_id = "chunk_001", title = "红岸", start_page = 1, end_page = 40, summary = "叶文洁进入红岸基地。", key_entities = { "叶文洁" } },
                { chunk_id = "chunk_002", title = "聚会", start_page = 240, end_page = 270, summary = "ETO秘密聚会。", key_entities = { "叶文洁" } },
            }
            state.raw_events = {
                { chapter = "红岸", chapter_index = 1, page = 20, event = "进入红岸基地。" },
                { chapter = "聚会", chapter_index = 15, page = 250, event = "ETO秘密聚会。" },
            }

            local runner = WikiTools.createExecutor(nil, state, { max_page = 100 })
            local page_out = runner.execute("read_wiki_pages", { targets = { "叶文洁" } })
            assert.is_truthy(page_out:find("进入红岸基地", 1, true))
            assert.is_truthy(page_out:find("小叶", 1, true))
            assert.is_nil(page_out:find("ETO统帅", 1, true)) -- Future fact blocked!
            assert.is_nil(page_out:find("统帅", 1, true)) -- Future alias blocked!

            local search_out = runner.execute("search_wiki", { keyword = "红岸" })
            assert.is_truthy(search_out:find("叶文洁", 1, true))
            local hidden_search = runner.execute("search_wiki", { keyword = "ETO" })
            assert.is_truthy(hidden_search:find("No Wiki matches", 1, true))

            local chunks_out = runner.execute("read_chunk_notes", { start_index = 1, end_index = 5 })
            assert.is_truthy(chunks_out:find("红岸", 1, true))
            assert.is_nil(chunks_out:find("ETO秘密聚会", 1, true))

            local ev_out = runner.execute("read_raw_events", { start_page = 1, end_page = 300 })
            assert.is_truthy(ev_out:find("进入红岸基地", 1, true))
            assert.is_nil(ev_out:find("ETO秘密聚会", 1, true))
            assert.are.equal(5, #runner.getTrace())
        end)

        it("assembles streamed OpenAI tool_calls and Anthropic tool_use blocks cleanly", function()
            local json = require("json")
            local oai_sse = table.concat({
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read_wiki_pages","arguments":"{\\"targets\\":"}}]}}]}',
                '',
                'data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"[\\"Alice\\"]}"}}]},"finish_reason":"tool_calls"}]}',
                '',
                'data: [DONE]',
                '',
            }, "\n")
            local norm_oai, err_oai = AIHelper:normalizeOpenRouterStream(oai_sse, "openai")
            assert.is_nil(err_oai)
            local dec_oai = json.decode(norm_oai)
            local calls, mode = AIHelper:extractToolCallsFromResponse(dec_oai, "openai")
            assert.are.equal("native", mode)
            assert.are.equal(1, #calls)
            assert.are.equal("read_wiki_pages", calls[1].name)
            assert.are.equal("Alice", calls[1].arguments.targets[1])

            -- Verify next-turn message appending & force_final tool removal
            local body = { model = "m", messages = { { role = "user", content = "start" } }, tools = WikiTools.getToolSchemas("openai"), tool_choice = "auto" }
            AIHelper:appendToolTurnToRequestBody(body, "openai", dec_oai, calls, { "# Alice\nHero." }, "native", true)
            assert.are.equal("tool", body.messages[3].role)
            assert.are.equal("call_1", body.messages[3].tool_call_id)
            assert.is_nil(body.tools)
            assert.is_nil(body.tool_choice)

            -- Anthropic streamed tool_use
            local ant_sse = table.concat({
                'data: {"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":"search_wiki","input":{}}}',
                '',
                'data: {"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\\"keyword\\":\\"Arrakis\\"}"}}',
                '',
                'data: {"type":"message_stop"}',
                '',
            }, "\n")
            local norm_ant, err_ant = AIHelper:normalizeOpenRouterStream(ant_sse, "anthropic")
            assert.is_nil(err_ant)
            local dec_ant = json.decode(norm_ant)
            local ant_calls, ant_mode = AIHelper:extractToolCallsFromResponse(dec_ant, "anthropic")
            assert.are.equal("native", ant_mode)
            assert.are.equal("search_wiki", ant_calls[1].name)
            assert.are.equal("Arrakis", ant_calls[1].arguments.keyword)

            -- Pure JSON action fallback
            local fb_calls, fb_mode = AIHelper:extractToolCallsFromResponse({
                choices = {{ message = { content = '{"tool_calls":[{"name":"list_wiki_index","arguments":{"category":"locations"}}]}' } }}
            }, "openai")
            assert.are.equal("json_fallback", fb_mode)
            assert.are.equal("list_wiki_index", fb_calls[1].name)
            assert.are.equal("locations", fb_calls[1].arguments.category)
        end)

        it("injects native tools when wiki_tools=true in buildComprehensiveRequest", function()
            local json = require("json")
            local orig_p, orig_s = AIHelper.providers, AIHelper.settings
            AIHelper.providers = {
                custom1 = { api_key = "k1", endpoint = "http://127.0.0.1:3425/v1/chat/completions", model = "group/kindle" },
            }
            AIHelper.settings = {
                primary_ai = { provider = "custom1", model = "group/kindle" },
                secondary_ai = { provider = "custom1", model = "group/kindle" },
            }
            local reqs = AIHelper:buildComprehensiveRequest(nil, nil, nil, "analyze", {
                wiki_tools = true,
                prefer_stream = true,
                system_prompt = "SYS",
            })
            local decoded = json.decode(reqs[1].body)
            assert.are.equal("openai", reqs[1].protocol)
            assert.are.equal("auto", decoded.tool_choice)
            assert.are.equal(5, #decoded.tools)
            assert.is_nil(decoded.response_format)
            AIHelper.providers, AIHelper.settings = orig_p, orig_s
        end)
    end)

    describe("Wave Parallelism & Concurrency Controls", function()
        it("defaults to 3 parallel workers, clamps custom values to 1..16, and drops to 1 under low memory", function()
            local utils = require("xray_utils")
            local orig_low_mem = utils.isLowMemory
            local fake_low_mem = false
            utils.isLowMemory = function() return fake_low_mem end

            local plugin = { ai_helper = { settings = {} } }
            for k, v in pairs(WikiEngine) do plugin[k] = v end

            assert.are.equal(3, plugin:getWikiConcurrency())

            plugin.ai_helper.settings.llm_wiki_concurrency = 0
            assert.are.equal(1, plugin:getWikiConcurrency())

            plugin.ai_helper.settings.llm_wiki_concurrency = 99
            assert.are.equal(16, plugin:getWikiConcurrency())

            plugin.ai_helper.settings.llm_wiki_concurrency = 6.8
            assert.are.equal(6, plugin:getWikiConcurrency())

            fake_low_mem = true
            assert.are.equal(1, plugin:getWikiConcurrency())
            assert.are.equal(6, plugin:getWikiConcurrency(true))

            utils.isLowMemory = orig_low_mem
        end)

        it("supports concurrent child process tracking and targeted/global cancellation in AIHelper", function()
            local tmp_dir = makeTempDir("ai_conc")
            local rf1 = tmp_dir .. "/r1.json"
            local rf2 = tmp_dir .. "/r2.json"
            local orig_reap = AIHelper._reapAsyncChild
            local orig_done = AIHelper._isAsyncChildDone
            local orig_term = AIHelper._terminateAsyncProcess
            local orig_sched = AIHelper._scheduleAsyncChildReap
            local terminated = {}

            AIHelper._isAsyncChildDone = function() return true end
            AIHelper._terminateAsyncProcess = function(_, pid)
                terminated[pid] = true
                return true
            end
            AIHelper._scheduleAsyncChildReap = function() return true end
            AIHelper._concurrent_children = {
                [501] = { uses_process_group = true, result_file = rf1 },
                [502] = { uses_process_group = true, result_file = rf2 },
            }

            -- Stale PID check must be rejected without touching valid concurrent children
            local stale_res, stale_err = AIHelper:checkAsyncResult(rf1, 999)
            assert.is_false(stale_res)
            assert.are.equal("error_stale", stale_err)

            -- Valid concurrent result resolves and clears only its own PID
            local f1 = io.open(rf1, "w")
            f1:write('200\ncustom1\n{"choices":[{"message":{"content":"{\\"chunk_summary\\":\\"ok\\"}"}}]}')
            f1:close()
            local parsed1 = AIHelper:checkAsyncResult(rf1, 501)
            assert.is_table(parsed1)
            assert.are.equal("ok", parsed1.chunk_summary)
            assert.is_nil(AIHelper._concurrent_children[501])
            assert.is_not_nil(AIHelper._concurrent_children[502])

            -- Global cancelAsyncChild() terminates remaining concurrent children
            assert.is_true(AIHelper:cancelAsyncChild())
            assert.is_true(terminated[502])
            assert.is_nil(AIHelper._concurrent_children)

            AIHelper._reapAsyncChild = orig_reap
            AIHelper._isAsyncChildDone = orig_done
            AIHelper._terminateAsyncProcess = orig_term
            AIHelper._scheduleAsyncChildReap = orig_sched
            cleanupDir(tmp_dir)
        end)

        it("runs Stage 1 chunks in parallel waves, preserves ascending write order, respects anthology boundaries, and steps down on HTTP 429", function()
            local UIManager = require("ui/uimanager")
            local orig_sched = UIManager.scheduleIn
            local orig_unsched = UIManager.unschedule
            local orig_apply = WikiCompiler.applyChunkWikiUpdate
            local orig_build_chunks = WikiChunker.buildChunksFromDocument
            local tmp_dir = makeTempDir("wave_s1")
            local book_path = tmp_dir .. "/book.epub"
            makeWikiSubdirs(WikiStore.getWikiDir(book_path))

            -- Deterministic scheduler queue
            local scheduled = {}
            local mock_time = 0
            UIManager.scheduleIn = function(_, delay, fn)
                table.insert(scheduled, { target = mock_time + (delay or 0), fn = fn })
                return fn
            end
            UIManager.unschedule = function(_, fn)
                for i = #scheduled, 1, -1 do
                    if scheduled[i].fn == fn then table.remove(scheduled, i) end
                end
            end
            local function drain(max_steps)
                local steps = 0
                while #scheduled > 0 and steps < (max_steps or 100) do
                    table.sort(scheduled, function(a, b) return a.target < b.target end)
                    local task = table.remove(scheduled, 1)
                    mock_time = task.target
                    steps = steps + 1
                    task.fn()
                end
            end

            -- 4 chunks: chunks 1-3 in story_a, chunk 4 in story_b
            WikiChunker.buildChunksFromDocument = function()
                return {
                    { index = 1, chunk_id = "chunk_001", title = "Ch 1", start_page = 1, end_page = 10, story_id = "story_a", text = "Text 1" },
                    { index = 2, chunk_id = "chunk_002", title = "Ch 2", start_page = 11, end_page = 20, story_id = "story_a", text = "Text 2" },
                    { index = 3, chunk_id = "chunk_003", title = "Ch 3", start_page = 21, end_page = 30, story_id = "story_a", text = "Text 3" },
                    { index = 4, chunk_id = "chunk_004", title = "Ch 4", start_page = 31, end_page = 40, story_id = "story_b", text = "Text 4" },
                }
            end

            local applied_order = {}
            WikiCompiler.applyChunkWikiUpdate = function(wdir, state, data, chunk, opts)
                table.insert(applied_order, chunk.index)
                return orig_apply(wdir, state, data, chunk, opts)
            end

            local wave_launch_sizes = {}
            local current_wave_active = 0
            local max_in_flight = 0
            local next_pid = 100
            local in_flight = {}
            local chunk2_429_fired = false

            local plugin = {
                ui = { document = { file = book_path, getProps = function() return { title = "WaveBook", authors = "Author" } end } },
                ai_helper = {
                    settings = {
                        llm_wiki_concurrency = 4, -- Higher than story_a's 3 chunks to test story boundary cutoff
                        llm_wiki_lint_interval = 50,
                        spoiler_setting = "full_book",
                    },
                    hasApiKey = function() return true end,
                    buildWikiBuildPrompt = function(_, _, _, ctx)
                        return "BUILD:" .. tostring(ctx.chunk.chunk_id), nil, nil, "SYS"
                    end,
                    buildWikiAnalyzePrompt = function() return "ANALYZE", nil, nil, "SYS" end,
                    buildComprehensiveRequest = function(_, _, _, _, prompt)
                        return {{ provider = "custom1", body = prompt }}
                    end,
                    makeRequestAsync = function(_, req_params, result_file, tool_opts)
                        next_pid = next_pid + 1
                        local prompt = req_params[1].body
                        current_wave_active = current_wave_active + 1
                        if current_wave_active > max_in_flight then max_in_flight = current_wave_active end
                        in_flight[next_pid] = {
                            prompt = prompt,
                            result_file = result_file,
                            concurrent = tool_opts and tool_opts.concurrent == true,
                            polls = 0,
                        }
                        return next_pid
                    end,
                    checkAsyncResult = function(_, result_file, pid)
                        local entry = in_flight[pid]
                        if not entry then return false, "error_stale", "missing" end
                        entry.polls = entry.polls + 1
                        -- Chunk 3 completes on poll 1, chunk 1 completes on poll 2 (out-of-order completion!)
                        if entry.prompt == "BUILD:chunk_001" and entry.polls < 2 then
                            return nil
                        end
                        if current_wave_active > 0 then
                            table.insert(wave_launch_sizes, current_wave_active)
                            current_wave_active = 0
                        end
                        in_flight[pid] = nil
                        if entry.prompt == "BUILD:chunk_002" and not chunk2_429_fired then
                            chunk2_429_fired = true
                            return false, "error_api", "HTTP 429: Rate limit exceeded"
                        end
                        if entry.prompt == "ANALYZE" then
                            return { characters = {}, locations = {}, terms = {}, timeline = {}, plot_arcs = {} }
                        end
                        local cid = entry.prompt:match("BUILD:(chunk_%d+)") or "chunk_000"
                        return { chunk_summary = "Summary for " .. cid, entity_updates = {}, timeline_events = {} }
                    end,
                    cancelAsyncChild = function(_, pid)
                        in_flight[pid] = nil
                        return true
                    end,
                },
            }
            for k, v in pairs(WikiEngine) do plugin[k] = v end

            local finished_ok, finished_built = nil, nil
            plugin:runWikiPipeline({
                is_manual = true,
                on_done = function(ok, _, built)
                    finished_ok = ok
                    finished_built = built
                end,
            })
            drain(200)

            assert.is_true(finished_ok)
            assert.are.equal(4, finished_built)
            -- Wave 1 must launch exactly 3 chunks (story_a only, NOT mixing story_b chunk 4!)
            assert.are.equal(3, max_in_flight)
            -- In Wave 1: chunk 1 succeeded, chunk 2 hit 429 (re-queued), chunk 3 succeeded -> applied in order 1, 3
            -- Then retry wave processed chunk 2 (index 2), then story_b wave processed chunk 4 (index 4)
            assert.are.same({ 1, 3, 2, 4 }, applied_order)

            local manifest = WikiStore.loadManifest(WikiStore.getWikiDir(book_path))
            assert.is_not_nil(manifest.ingested.chunk_001)
            assert.is_not_nil(manifest.ingested.chunk_002)
            assert.is_not_nil(manifest.ingested.chunk_003)
            assert.is_not_nil(manifest.ingested.chunk_004)

            UIManager.scheduleIn = orig_sched
            UIManager.unschedule = orig_unsched
            WikiCompiler.applyChunkWikiUpdate = orig_apply
            WikiChunker.buildChunksFromDocument = orig_build_chunks
            cleanupDir(tmp_dir)
        end)

        it("runs Stage 2 dual batches in parallel when concurrency >= 2 and publishes merged X-Ray", function()
            local UIManager = require("ui/uimanager")
            local orig_sched = UIManager.scheduleIn
            local orig_unsched = UIManager.unschedule
            local orig_batches = WikiCompiler.buildAnalysisBatches
            local tmp_dir = makeTempDir("wave_s2")
            local book_path = tmp_dir .. "/book.epub"
            local wiki_dir = WikiStore.getWikiDir(book_path)
            makeWikiSubdirs(wiki_dir)

            local scheduled, mock_time = {}, 0
            UIManager.scheduleIn = function(_, delay, fn)
                table.insert(scheduled, { target = mock_time + (delay or 0), fn = fn })
                return fn
            end
            UIManager.unschedule = function() end
            local function drain()
                local steps = 0
                while #scheduled > 0 and steps < 50 do
                    table.sort(scheduled, function(a, b) return a.target < b.target end)
                    local task = table.remove(scheduled, 1)
                    mock_time = task.target
                    steps = steps + 1
                    task.fn()
                end
            end

            WikiCompiler.buildAnalysisBatches = function()
                return {
                    { scope = "characters_plot", index_markdown = "# Index" },
                    { scope = "world_timeline", index_markdown = "# Index" },
                }
            end

            local state = WikiStore.newEmptyState({ title = "DualBook", author = "Author" })
            local launched_concurrent = 0
            local pids = {}
            local next_pid = 200
            local plugin = {
                ui = { document = { file = book_path, getProps = function() return { title = "DualBook", authors = "Author" } end } },
                ai_helper = {
                    settings = { llm_wiki_concurrency = 3, spoiler_setting = "full_book" },
                    hasApiKey = function() return true end,
                    buildWikiAnalyzePrompt = function(_, _, _, ctx) return "SCOPE:" .. ctx.scope, nil, nil, "SYS" end,
                    buildComprehensiveRequest = function(_, _, _, _, prompt) return {{ provider = "custom1", body = prompt }} end,
                    makeRequestAsync = function(_, req_params, _, tool_opts)
                        next_pid = next_pid + 1
                        if tool_opts and tool_opts.concurrent then launched_concurrent = launched_concurrent + 1 end
                        pids[next_pid] = req_params[1].body
                        return next_pid
                    end,
                    checkAsyncResult = function(_, _, pid)
                        local scope = pids[pid]
                        pids[pid] = nil
                        if scope == "SCOPE:characters_plot" then
                            return {
                                characters = {{ name = "Ye Wenjie", role = "Astrophysicist", description = "Detailed arc." }},
                                plot_arcs = {{ title = "Red Coast", summary = "First contact arc." }},
                            }
                        else
                            return {
                                locations = {{ name = "Red Coast Base", description = "Secret radar mountain." }},
                                terms = {{ name = "Sophon", description = "Proton supercomputer." }},
                                timeline = {{ chapter = "Ch 1", page = 10, event = "Signal transmitted." }},
                            }
                        end
                    end,
                },
            }
            for k, v in pairs(WikiEngine) do plugin[k] = v end

            local done_ok, done_res = nil, nil
            plugin:analyzeFromWiki({ wiki_dir = wiki_dir, state = state, skip_save = true }, function(ok, res)
                done_ok = ok
                done_res = res
            end)
            drain()

            assert.is_true(done_ok)
            assert.are.equal(2, launched_concurrent)
            assert.are.equal(1, done_res.characters)
            assert.are.equal(1, done_res.locations)
            assert.are.equal(1, done_res.terms)
            assert.are.equal(1, done_res.timeline)
            assert.are.equal(1, done_res.arcs)

            UIManager.scheduleIn = orig_sched
            UIManager.unschedule = orig_unsched
            WikiCompiler.buildAnalysisBatches = orig_batches
            cleanupDir(tmp_dir)
        end)

        it("exposes concurrency setting in Wiki menu and saves selected preset via showWikiConcurrencySelector", function()
            local UIManager = require("ui/uimanager")
            local orig_show = UIManager.show
            local orig_close = UIManager.close
            local shown_widgets = {}
            UIManager.show = function(_, w) table.insert(shown_widgets, w) end
            UIManager.close = function() end

            local saved_payload = nil
            local plugin = {
                ai_helper = {
                    settings = { llm_wiki_concurrency = 3 },
                    saveSettings = function(self, patch)
                        saved_payload = patch
                        for k, v in pairs(patch) do self.settings[k] = v end
                    end,
                },
            }
            for k, v in pairs(WikiEngine) do plugin[k] = v end
            for k, v in pairs(WikiUI) do plugin[k] = v end

            local menu = plugin:getWikiSettingsMenu()
            assert.are.equal("function", type(menu[1].text_func))
            assert.is_truthy(menu[1].text_func():find("(3)", 1, true))

            plugin:showWikiConcurrencySelector()
            local dlg = shown_widgets[#shown_widgets]
            assert.is_table(dlg)
            -- Row 2, button 2 is preset "6"
            assert.are.equal("6", dlg.buttons[2][2].text)
            dlg.buttons[2][2].callback()
            assert.are.equal(6, saved_payload.llm_wiki_concurrency)
            assert.is_truthy(menu[1].text_func():find("(6)", 1, true))

            UIManager.show = orig_show
            UIManager.close = orig_close
        end)
    end)
end)
