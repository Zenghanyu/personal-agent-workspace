# frozen_string_literal: true

require "minitest/autorun"
require_relative "coordination"

class CoordinationTest < Minitest::Test
  def setup
    @options = [
      { "slot" => 0, "tool" => "OpenClaw", "device" => "VPS", "updated" => 0, "available" => true },
      { "slot" => 1, "tool" => "OMP", "project" => "Studio", "device" => "Mac", "updated" => 100, "available" => true },
      { "slot" => 2, "tool" => "Codex CLI", "project" => "Studio2", "device" => "Mac", "updated" => 400, "available" => true }
    ]
  end

  def preview(text)
    Workspace::Coordination.new("prompt" => text, "candidates" => @options).proposal
  end

  def test_parallel_and_barrier
    steps = preview("并行：OMP 分析版本；Studio2 检查回归，然后 OpenClaw 写发布清单")["steps"]
    assert_equal [1, 2, 0], steps.map { |s| s["slot"] }
    assert_equal [[], [], [0, 1]], steps.map { |s| s["after"] }
    assert_equal "Studio2 检查回归", steps[1]["prompt"]
    steps = preview("让 OMP 写文档，同时让 Codex CLI 跑测试，然后 OMP 整理变更")["steps"]
    assert_equal [1, 2, 1], steps.map { |s| s["slot"] }
    assert_equal [[], [], [0, 1]], steps.map { |s| s["after"] }
  end

  def test_serial_and_unknown
    steps = preview("1. 找出异常\n2. OMP 补单测\n3. OMP 跑单测")["steps"]
    assert_equal [nil, 1, 1], steps.map { |s| s["slot"] }
    assert_equal [[], [0], [1]], steps.map { |s| s["after"] }
    assert_equal "choose_agent", steps[0]["issue"]
    assert_equal "session_missing", preview("Claude Code review then OpenClaw explain")["steps"][0]["issue"]
  end

  def test_no_silent_fallback_to_other_session
    @options << @options[1].merge("slot" => 3, "updated" => 900, "available" => false)
    assert_equal "session_busy", preview("OMP test then Studio review")["steps"][0]["issue"]
    @options << @options[1].merge("slot" => 4, "updated" => 905)
    assert_equal "ambiguous_session", preview("OMP test then Studio review")["steps"][0]["issue"]
  end

  def test_overlapping_device_names_and_explicit_pairs
    @options << @options[1].merge("slot" => 3, "device" => "Mac Mini", "updated" => 300)
    assert_equal 3, preview("Mac Mini上的OMP测试，然后 OpenClaw 汇总")["steps"][0]["slot"]
    assert_equal 1, preview("Mac上的OMP测试，然后 OpenClaw 汇总")["steps"][0]["slot"]
    assert_equal "ambiguous_session", preview("Mac 和 Mac Mini OMP，然后 OpenClaw 汇总")["steps"][0]["issue"]
  end

  def test_parallel_writers_and_limits
    steps = preview("并行：OMP 检查；OMP 改代码")["steps"]
    assert_equal "same_session", steps[1]["issue"]
    assert_nil steps[1]["slot"]
    assert_equal "split_needed", preview("让 OMP 分析")["issue"]
    assert_equal "plan_limit", preview((["a"] * 11).join("\n"))["issue"]
    assert_equal [0, 0], preview("parallel: OpenClaw plan; OpenClaw review")["steps"].map { |s| s["slot"] }
  end
end
