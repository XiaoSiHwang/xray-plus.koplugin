-- spec/xray_fetch_spec.lua
-- Unit tests for the refactored Wiki-First xray_fetch thin routing layer and retained helpers.
require("spec/spec_helper")

local xray_fetch = require("xray_fetch")

describe("xray_fetch (Wiki-First Routing & Retained Helpers)", function()
    local plugin

    before_each(function()
        plugin = createMockPlugin()
        for k, v in pairs(xray_fetch) do
            plugin[k] = v
        end
        plugin.log = function() end
    end)

    describe("isRequestTimedOut", function()
        it("detects elapsed timeout accurately", function()
            local now = os.time()
            assert.is_false(plugin:isRequestTimedOut(now, 30))
            assert.is_true(plugin:isRequestTimedOut(now - 35, 30))
            assert.is_false(plugin:isRequestTimedOut(nil, 30))
        end)
    end)

    describe("cancelActiveAIRequest", function()
        it("invokes cancel callback or cancels async child and clears state", function()
            local cancel_called = false
            plugin._active_ai_cancel = function() cancel_called = true end
            plugin.bg_fetch_active = true

            plugin:cancelActiveAIRequest("user cancelled")
            assert.is_true(cancel_called)
            assert.is_nil(plugin._active_ai_cancel)
            assert.is_false(plugin.bg_fetch_active)

            local child_cancelled = false
            plugin.ai_helper = {
                _async_child_pid = 999,
                cancelAsyncChild = function() child_cancelled = true end,
            }
            plugin:cancelActiveAIRequest("fallback cancel")
            assert.is_true(child_cancelled)
        end)
    end)

    describe("Wiki-First entry routing", function()
        it("fetchFromAI routes to runInteractiveWikiFetch(false)", function()
            local captured = nil
            plugin.runInteractiveWikiFetch = function(_, is_update) captured = is_update end
            plugin:fetchFromAI()
            assert.are.equal(false, captured)
        end)

        it("updateFromAI routes to runInteractiveWikiFetch(true)", function()
            local captured = nil
            plugin.runInteractiveWikiFetch = function(_, is_update) captured = is_update end
            plugin:updateFromAI()
            assert.are.equal(true, captured)
        end)

        it("queueSequentialChapterScan routes chapters directly into runWikiPipeline", function()
            local received = nil
            plugin.runWikiPipeline = function(_, opts) received = opts end
            local chapters = { { title = "Chapter 1", page = 1, toc_index = 1 } }
            plugin:queueSequentialChapterScan(chapters, true, nil, nil, true)
            assert.is_not_nil(received)
            assert.are.equal(chapters, received.target_chapters)
            assert.is_true(received.is_manual)
            assert.is_true(received.force_rescan)
        end)

        it("queueSequentialChapterScan completes immediately on empty chapter list", function()
            local done_ok, done_cnt
            plugin:queueSequentialChapterScan({}, true, nil, function(ok, _, cnt)
                done_ok = ok
                done_cnt = cnt
            end)
            assert.is_true(done_ok)
            assert.are.equal(0, done_cnt)
        end)

        it("cancelSequentialChapterScan delegates to cancelWikiScan", function()
            local cancelled = false
            plugin.cancelWikiScan = function() cancelled = true end
            plugin.is_sequential_scan_active = true
            plugin:cancelSequentialChapterScan()
            assert.is_true(cancelled)
            assert.is_false(plugin.is_sequential_scan_active)
        end)

        it("fetchMoreCharacters and fetchMoreTerms trigger Stage-2 Wiki re-analysis", function()
            local count = 0
            plugin.triggerManualWikiAnalysis = function() count = count + 1 end
            plugin:fetchMoreCharacters()
            plugin:fetchMoreTerms()
            assert.are.equal(2, count)
        end)
    end)

    describe("fetchSingleWord local Wiki-first lookup", function()
        it("displays local Wiki character immediately without firing an AI request", function()
            local shown = nil
            local ai_called = false
            plugin.lookupWordInLocalWiki = function(_, word)
                if word == "罗辑" then
                    return { category = "characters", item = { name = "罗辑", description = "面壁者。" } }
                end
            end
            plugin.showCharacterDetails = function(_, item) shown = item end
            plugin.ai_helper = {
                hasApiKey = function() ai_called = true; return true end,
            }

            plugin:fetchSingleWord("罗辑")
            assert.is_not_nil(shown)
            assert.are.equal("罗辑", shown.name)
            assert.is_false(ai_called)
        end)
    end)

    describe("updateEntityDescPreservingPrior", function()
        it("updates description directly when no prior section exists", function()
            local ent = { name = "Alice", description = "Old desc" }
            plugin:updateEntityDescPreservingPrior(ent, "New desc", "description")
            assert.are.equal("New desc", ent.description)
        end)
    end)
end)
