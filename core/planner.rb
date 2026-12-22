# frozen_string_literal: true

require "json"

module Workspace
  # Input is a capability snapshot from the paired device, never a model grant.
  class Planner
    MODES = %w[autonomous assisted custom].freeze
    TOOLS = {
      "Codex App" => /(?<![a-z0-9_-])codex\s*(?:app|desktop|桌面版)(?![a-z0-9_-])/i,
      "Codex CLI" => /(?<![a-z0-9_-])codex\s*(?:cli|命令行)(?![a-z0-9_-])/i,
      "Claude Code" => /(?<![a-z0-9_-])claude(?:\s*code)?(?![a-z0-9_-])/i,
      "OMP" => /(?<![a-z0-9_-])(?:omp|oh[\s-]*my[\s-]*pi)(?![a-z0-9_-])/i,
      "DeepSeek Harness" => /(?<![a-z0-9_-])(?:deepseek\s*harness|dsh)(?![a-z0-9_-])/i
    }.freeze
    CONTINUE = /\A(?:请|帮我|请帮我)?\s*(?:继续|接着|接续|恢复上次|resume\b|continue\b)/i

    def self.matching_tools(text)
      names = TOOLS.select { |_, pattern| pattern.match?(text) }.keys
      if !names.any? { |name| name.start_with?("Codex ") } &&
         text.match?(/(?<![a-z0-9_-])codex(?![a-z0-9_-])/i)
        names.concat(["Codex App", "Codex CLI"])
      end
      names
    end

    # Match complete names, including "Mac Mini" beside Chinese text.
    # A separate mention of "Mac" still counts as a second target.
    def self.matching_names(names, text)
      grouped = names.compact.uniq.reject(&:empty?).group_by(&:downcase)
      return [] if grouped.empty?

      patterns = grouped.keys.sort_by { |name| -name.length }.map do |name|
        left = name.match?(/\A[a-z0-9_-]/) ? "(?<![a-z0-9_-])" : ""
        right = name.match?(/[a-z0-9_-]\z/) ? "(?![a-z0-9_-])" : ""
        "#{left}#{Regexp.escape(name)}#{right}"
      end
      text.downcase.scan(Regexp.new(patterns.join("|"))).uniq.flat_map { |name| grouped.fetch(name) }
    end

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
      elsif @request["ref"] || (@prompt.match?(CONTINUE) && !@prompt.match?(/继续\s*(?:聊|解释|说|回答)/))
        resume
      else
        authorize("chat")
      end
    end

    private

    def resume
      tools = @request["ref"] ? [] : self.class.matching_tools(@prompt)
      generic = tools == ["Codex App", "Codex CLI"] && !TOOLS["Codex App"].match?(@prompt)
      return blocked("ambiguous_tool") if tools.length > 1 && !generic

      matches = candidates(tools)
      return blocked("ambiguous_project") if matches.nil?
      return blocked("session_missing") if matches.empty?

      # A recent busy thread must never silently redirect to an older one.
      first, second = matches.sort_by { |s| -s.fetch("updated") }
      if second && (first["updated"] - second["updated"]).abs < 30
        return blocked("ambiguous_session")
      end
      if first["state"] == "busy"
        answer = blocked("session_busy")
        # A preview may identify the blocked session. Only an explicit plan can reserve it.
        if @request["preview"] && first["canWaitForIdle"] == true &&
           @request.fetch("grants", []).include?("resume") && matches.count { |s| s["ref"] == first["ref"] } == 1
          answer["busyRef"] = first["ref"]
        end
        return answer
      end
      return blocked("read_only") unless first["resumable"] && first["state"] == "idle"

      authorize("resume", first["ref"])
    end

    def candidates(tools)
      if @request["ref"]
        return @sessions.select { |s| s["ref"] == @request["ref"] }
      end

      choices = @sessions
      if @request["project"]
        choices = choices.select { |s| s["project"] == @request["project"] }
      else
        projects = self.class.matching_names(choices.map { |s| s["project"] }, @prompt)
        return nil if projects.length > 1
        unless projects.empty?
          choices = choices.select { |s| projects.include?(s["project"]) }
        end
      end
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
