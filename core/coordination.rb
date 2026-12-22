# frozen_string_literal: true

require_relative "planner"

module Workspace
  # Preview only. The input contains candidate labels and temporary indexes, no session credentials.
  class Coordination
    NEXT_STAGE = /(?:[，,。]?\s*(?:然后|接下来|接着让|最后让|完成后再|之后再)|,?\s+\bthen\s+)/i
    TOGETHER = /(?:[，,。]?\s*(?:同时|并行让)|,?\s+\b(?:in parallel|meanwhile)\s+)/i
    PARALLEL_PREFIX = /\A(?:并行|并发|同时|parallel)\s*[:：]?\s*/i
    ASSISTANT = /open\s*claw|个人助手|(?<![a-z])link(?![a-z])|龙虾/i

    def initialize(input)
      @prompt = input.fetch("prompt").strip
      @options = input.fetch("candidates")
    end

    def proposal
      stages = groups
      count = stages.sum(&:length)
      return { "issue" => "split_needed", "steps" => [] } if count < 2
      return { "issue" => "plan_limit", "steps" => [] } if count > 10

      result = []
      parents = []
      stages.each do |stage|
        start = result.length
        used = []
        stage.each do |text|
          pick, issue = candidate(text)
          if pick && pick["tool"] != "OpenClaw"
            if used.include?(pick["slot"])
              pick = nil
              issue = "same_session"
            else
              used << pick["slot"]
            end
          end
          result << { "prompt" => text, "slot" => pick && pick["slot"], "after" => parents, "issue" => issue }
        end
        parents = (start...result.length).to_a
      end
      { "steps" => result }
    end

    private

    def groups
      stages = []
      # A semicolon or numbered line is a new stage unless the user labels the group parallel.
      @prompt.gsub(/\r\n?/, "\n").split(NEXT_STAGE).each do |block|
        block = block.strip.sub(/\A[，,：:]\s*/, "")
        parallel = PARALLEL_PREFIX.match?(block)
        block = block.sub(PARALLEL_PREFIX, "")
        stage = []
        block.split(/[\n;；]+/).each do |part|
          line = part.strip.sub(/\A(?:[-•]|\d{1,2}[\.、)）])\s*/, "")
          together = line.match?(/\A(?:同时|并行|meanwhile\b)/i)
          parts = line.sub(PARALLEL_PREFIX, "").split(TOGETHER).map(&:strip).reject(&:empty?)
          next if parts.empty?

          if !parallel && !together && !stage.empty?
            stages << stage
            stage = []
          end
          stage.concat(parts)
        end
        stages << stage unless stage.empty?
      end
      stages
    end

    def matching_names(field, text)
      names = @options.map { |item| item[field] }.compact.uniq
      names.select! { |name| name.length > 1 && text.downcase.include?(name.downcase) }
      names.reject { |name| names.any? { |other| other.length > name.length && other.downcase.include?(name.downcase) } }
    end

    def candidate(text)
      tools = Planner::TOOLS.select { |_, regex| regex.match?(text) }.keys
      tools = ["Codex App", "Codex CLI"] if tools.empty? && text.match?(/codex/i)
      tools << "OpenClaw" if text.match?(ASSISTANT)
      projects = matching_names("project", text)
      devices = matching_names("device", text)
      return [nil, "ambiguous_session"] if projects.length > 1 || devices.length > 1
      return [nil, "choose_agent"] if tools.empty? && projects.empty? && devices.empty?

      hits = @options.select do |item|
        (tools.empty? || tools.include?(item["tool"])) &&
          (devices.empty? || devices.include?(item["device"])) &&
          (projects.empty? || projects.include?(item["project"]) || tools == ["OpenClaw"])
      end
      return [nil, "session_missing"] if hits.empty?
      return [nil, "ambiguous_session"] if hits.map { |item| [item["device"], item["project"], item["tool"]] }.uniq.length > 1

      first, second = hits.sort_by { |hit| -hit.fetch("updated") }
      return [nil, "ambiguous_session"] if second && (first["updated"] - second["updated"]).abs < 30
      return [nil, "session_busy"] unless first.fetch("available")

      [first, nil]
    end
  end
end

if $PROGRAM_NAME == __FILE__
  puts JSON.generate(Workspace::Coordination.new(JSON.parse($stdin.read)).proposal)
end
