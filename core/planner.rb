# frozen_string_literal: true

require "json"

module Workspace
  # Input is a capability snapshot from the paired device, never a model grant.
  class Planner
    MODES = %w[autonomous assisted custom].freeze
    TOOLS = {
      "Codex App" => /codex\s*(?:app|desktop|桌面版)/i,
      "Codex CLI" => /codex\s*(?:cli|命令行)/i,
      "Claude Code" => /(?<![a-z])claude(?:\s*code)?(?![a-z])/i,
      "OMP" => /(?<![a-z])omp(?![a-z])|oh.my.pi/i,
      "DeepSeek Harness" => /deepseek\s*harness|(?<![a-z])dsh(?![a-z])/i
    }.freeze
    CONTINUE = /\A(?:请|帮我|请帮我)?\s*(?:继续|接着|接续|恢复上次|resume\b|continue\b)/i

    def initialize(request)
      @request = request
      @prompt = request.fetch("prompt").strip
      @sessions = request.fetch("sessions", [])
      @mode = request.fetch("mode", "autonomous")
    end

    def plan
      return blocked("invalid_mode") unless MODES.include?(@mode)
      return blocked("empty_prompt") if @prompt.empty?

      if @request["intent"] == "chat"
        authorize("chat")
      elsif @request["ref"] || (@prompt.match?(CONTINUE) && !@prompt.match?(/继续(?:聊|解释|说|回答)/))
        resume
      else
        authorize("chat")
      end
    end

    private

    def resume
      matches = candidates
      return blocked("session_missing") if matches.empty?

      # A recent busy thread must never silently redirect to an older one.
      first, second = matches.sort_by { |s| -s.fetch("updated") }
      if second && (first["updated"] - second["updated"]).abs < 30
        return blocked("ambiguous_session")
      end
      return blocked("session_busy") if first["state"] == "busy"
      return blocked("read_only") unless first["resumable"]

      authorize("resume", first["ref"])
    end

    def candidates
      if @request["ref"]
        return @sessions.select { |s| s["ref"] == @request["ref"] }
      end

      choices = @sessions
      if @request["project"]
        choices = choices.select { |s| s["project"] == @request["project"] }
      else
        projects = choices.map { |s| s["project"] }.compact.uniq.select do |project|
          project.length > 1 && @prompt.downcase.include?(project.downcase)
        end
        unless projects.empty?
          choices = choices.select { |s| projects.include?(s["project"]) }
        end
      end
      tools = TOOLS.select { |_, pattern| pattern.match?(@prompt) }.keys
      tools = ["Codex App", "Codex CLI"] if tools.empty? && @prompt.match?(/codex/i)
      choices = choices.select { |s| tools.include?(s["tool"]) } unless tools.empty?
      choices
    end

    def authorize(action, ref = nil)
      return blocked("not_granted") unless @request.fetch("grants", []).include?(action)

      approved = @mode == "autonomous" ||
                 (@mode == "custom" && @request.fetch("automatic", []).include?(action))
      { "action" => action, "ref" => ref, "approval" => !approved }
    end

    def blocked(reason)
      { "action" => "blocked", "reason" => reason }
    end
  end
end

if $PROGRAM_NAME == __FILE__
  input = JSON.parse($stdin.read)
  puts JSON.generate(Workspace::Planner.new(input).plan)
end
