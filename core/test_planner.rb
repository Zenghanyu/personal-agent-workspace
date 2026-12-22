# frozen_string_literal: true

require "minitest/autorun"
require_relative "planner"

class PlannerTest < Minitest::Test
  def setup
    @recent = { "ref" => "abc", "tool" => "Codex App", "project" => "web",
                "updated" => 500, "resumable" => true, "state" => "idle" }
    @older = @recent.merge("ref" => "def", "tool" => "OMP", "project" => "ios", "updated" => 100)
  end

  def plan(prompt = "继续刚才的工作", options = {})
    Workspace::Planner.new({
      "prompt" => prompt, "sessions" => [@older, @recent], "grants" => %w[chat resume]
    }.merge(options)).plan
  end

  def test_default_autonomous_and_latest
    assert_equal({ "action" => "resume", "ref" => "abc", "approval" => false }, plan)
    assert_equal "chat", plan("分析一下这个项目")["action"]
    assert_equal "def", plan("继续 OMP 任务")["ref"]
    assert_equal "def", plan("继续OMP任务")["ref"]
    assert_equal "def", plan("继续 iOS 项目")["ref"]
    assert_equal "chat", plan("继续解释")["action"]
    assert_equal "def", plan("继续", "project" => "ios")["ref"]
    assert_equal "session_missing", plan("继续 Codex CLI")["reason"]
  end

  def test_no_silent_fallback
    @recent["state"] = "busy"
    assert_equal "session_busy", plan["reason"]
    assert_equal "session_missing", plan("继续", "ref" => "unknown")["reason"]
    @older["updated"] = 499
    assert_equal "ambiguous_session", plan["reason"]
    assert_equal "def", plan("继续", "ref" => "def")["ref"]
  end

  def test_exact_names_and_multiple_mentions
    @older["project"] = "web-api"
    assert_equal "def", plan("继续WEB-API项目")["ref"]
    assert_equal "abc", plan("继续 web 项目")["ref"]
    assert_equal "ambiguous_project", plan("继续 web 和 web-api")["reason"]
    assert_equal "chat", plan("继续 解释一下")["action"]
    @older["project"] = "C++"
    assert_equal "def", plan("接续 C++")["ref"]
    @recent["state"] = "unknown"
    assert_equal "read_only", plan["reason"]
    assert_empty Workspace::Planner.matching_names(%w[web Mac], "webkit machine sample-web")
  end

  def test_busy_identity_is_available_only_in_an_eligible_preview
    @recent.merge!("state" => "busy", "resumable" => false, "canWaitForIdle" => true)
    expected = { "action" => "blocked", "reason" => "session_busy" }
    assert_equal expected, plan
    assert_equal expected, plan("继续", "preview" => true, "grants" => ["chat"])
    assert_equal expected.merge("busyRef" => "abc"), plan("继续", "preview" => true)
    assert_equal "def", plan("继续 OMP", "preview" => true)["ref"]
    @older["updated"] = 495
    assert_equal({ "action" => "blocked", "reason" => "ambiguous_session" }, plan("继续", "preview" => true))
    @recent["canWaitForIdle"] = false
    assert_equal expected, plan("继续 Codex", "preview" => true)
  end

  def test_tool_ambiguity_does_not_select_the_latest_or_an_unrelated_tool
    ["继续 Codex 和 OMP", "Continue Codex App and Codex CLI", "继续ClaudeCode和OMP"].each do |prompt|
      assert_equal "ambiguous_tool", plan(prompt)["reason"]
    end
    assert_equal "abc", plan("继续 Codex")["ref"]
    assert_equal "def", plan("继续 Oh My Pi")["ref"]
    assert_empty Workspace::Planner.matching_tools("omp-server app_codex mydsh example")
    assert_equal ["DeepSeek Harness"], Workspace::Planner.matching_tools("继续 DeepSeek Harness")
    assert_equal ["Codex CLI"], Workspace::Planner.matching_tools("继续Codex命令行")
    assert_equal ["Claude Code"], Workspace::Planner.matching_tools("继续ClaudeCode")
  end

  def test_grants_bound_all_modes
    assert_equal "chat", plan("继续聊天", "intent" => "chat")["action"]
    assert plan("继续", "mode" => "assisted")["approval"]
    assert plan("继续", "mode" => "custom", "automatic" => ["chat"])["approval"]
    refute plan("继续", "mode" => "custom", "automatic" => ["resume"])["approval"]
    assert_equal "not_granted", plan("继续", "grants" => ["chat"])["reason"]
    assert_equal "invalid_mode", plan("继续", "mode" => "other")["reason"]
  end
end
