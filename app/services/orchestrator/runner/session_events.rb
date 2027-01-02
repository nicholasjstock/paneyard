require "json"

module Orchestrator
  module Runner
    # One normalized event model for a session, whichever CLI and whichever
    # file it was read from (docs/session-events.md is the contract).
    #
    # Sources, all already on the runner's disk (nothing is stored for this):
    #
    #   process stream  <session dir>/events*.jsonl: script/process_session's
    #                   record of claude -p stream-json, `codex exec --json`
    #                   (and, as far as its code still works, opencode
    #                   --format json) plus its own paneyard_* lines. The
    #                   earlier attempts' events-<ts>.jsonl come first, in
    #                   order, each opened by a `launch` status event.
    #   CLI log         the CLI's own session log of a herdr session: claude's
    #                   <config>/projects/<cwd>/<id>.jsonl, codex's rollout
    #                   file, live or as the copy Transcripts.save kept.
    #
    # `normalize` turns one raw line into zero or more events (no seq: the
    # reader numbers them in order), and `lines` renders events as the
    # transcript lines `paneyard attach` shows. Runner::Process's rendered
    # transcript is nothing but `lines(events)`; there is no second parser.
    #
    # Private keys start with "_" (`_r`, how an event rendered as a line
    # before this model existed); `public_event` strips them.
    module SessionEvents
      module_function

      SCHEMA = 1
      # Caps, in characters of a field, applied by the normalizer. An event
      # cut to them says so in `clipped`: { "<field>" => its full size }.
      FIELD_CHARS = 8_000
      # A read answers at most this many events, and stops earlier once their
      # text and JSON come to READ_CHARS (the event that crosses it is
      # included, so a read always makes progress).
      EVENTS_PER_READ = 500
      READ_CHARS = 200_000
      # What a rendered line keeps (as it always did).
      INPUT_RECORDED_CHARS = 4_000 # script/process_session's own cut of an input
      LINE_CHARS = 2_000
      INPUT_LINE_CHARS = 300
      RESULT_LINE_CHARS = 500

      # --- reading files -------------------------------------------------------

      # The events in `files`, in order, from position `from` on: { "from",
      # "next", "events" }. A negative `from` is the last -from events. A
      # final line that is not yet newline-terminated is still being written
      # and is left for the next read, so a position stays valid as files grow.
      # `launches` opens each file after the first with a launch event.
      def read(files, from:, launches: true)
        all = collect(files, launches:)
        from = from.to_i.negative? ? [ all.size + from.to_i, 0 ].max : [ from.to_i, all.size ].min
        taken = []
        chars = 0
        all.drop(from).each do |event|
          break if taken.size >= EVENTS_PER_READ || (taken.any? && chars >= READ_CHARS)

          chars += event.to_json.size
          taken << event
        end
        { "from" => from, "next" => from + taken.size, "events" => taken.each_with_index.map { |event, i| { "seq" => from + i }.merge(public_event(event)) } }
      end

      # Every event (no seq yet, private keys kept), and the whole file list
      # rendered by `lines` works from the same.
      def collect(files, launches: true)
        attempt = 0
        files.flat_map do |path|
          lines = complete_lines(path)
          next [] if lines.empty?

          attempt += 1
          events = lines.flat_map { |line| normalize(line) }
          launch = launches ? [ { "at" => first_at(lines), "kind" => "status", "state" => "launch", "attempt" => attempt } ] : []
          launch + events
        end
      end

      def complete_lines(path)
        return [] unless File.file?(path)

        text = File.read(path, mode: "r:UTF-8").scrub
        lines = text.lines
        lines.pop if lines.any? && !text.end_with?("\n")
        lines.map(&:chomp).reject(&:empty?)
      rescue SystemCallError
        []
      end

      def first_at(lines)
        event = parse(lines.first)
        event && event["type"] == "paneyard_input" ? event["at"] : nil
      end

      def public_event(event)
        event.reject { |key, _| key.start_with?("_") }
      end

      # --- one raw line -> events ----------------------------------------------

      def normalize(line)
        raw = parse(line)
        return [ note(nil, "raw", line) ] unless raw

        at = raw["timestamp"].is_a?(String) ? raw["timestamp"] : nil
        case raw["type"]
        when "paneyard_input"
          event = build("input", raw["at"], "text" => raw["text"].to_s, "_r" => "prompt")
          # script/process_session records at most INPUT_RECORD_CHARS of an input.
          event["clipped"] = { "text" => raw["chars"] } if raw["chars"].to_i > INPUT_RECORDED_CHARS
          [ event ]
        when "paneyard_turn_end" then [ status(nil, "turn_end", "code" => raw["status"], "_r" => "turn_process") ]
        when "paneyard_exit" then [ status(nil, "exit", "code" => raw["status"]) ]
        when "system"
          raw["subtype"] == "init" ? [ status(at, "session", "model" => raw["model"], "session" => raw["session_id"]) ] : []
        when "thread.started" then [ status(at, "session", "session" => raw["thread_id"], "_r" => "codex") ]
        when "assistant", "user" then claude_message(raw, at)
        when "result" then [ claude_result(raw, at) ]
        when "item.completed" then codex_item(raw["item"] || {}, at)
        when "turn.completed" then [ status(at, "turn_end", "usage" => usage(raw["usage"], "cached_input_tokens")) ]
        when "turn.failed", "error"
          error = raw["error"]
          [ note(at, raw["type"], (error.is_a?(Hash) ? error["message"] : nil) || raw["message"]) ]
        when "step_start" then [ status(at, "session", "session" => raw["sessionID"], "_r" => "opencode") ]
        when "text" then [ message(at, raw.dig("part", "text")) ]
        when "tool_use"
          part = raw["part"] || {}
          [ tool_call(at, part["callID"] || part["id"], part["tool"] || part["toolName"], part.dig("state", "input"), "_r" => "name_only") ]
        when "step_finish" then [ opencode_finish(raw, at) ]
        when "response_item", "event_msg", "session_meta" then codex_log(raw, at)
        else []
        end.compact
      end

      # claude's stream-json and its own session log share this shape.
      def claude_message(raw, at)
        return [] if raw["isMeta"]

        message = raw["message"]
        role = raw["type"]
        content = message.is_a?(Hash) ? message["content"] : nil
        content = [ content ] if content.is_a?(String)
        Array(content).filter_map do |part|
          part = { "type" => "text", "text" => part } if part.is_a?(String)
          case part["type"]
          when "text" then role == "user" ? build("input", at, "text" => part["text"].to_s, "_r" => "plain") : message(at, part["text"])
          when "thinking" then part["thinking"].to_s.empty? ? nil : thinking(at, part["thinking"])
          when "tool_use" then tool_call(at, part["id"], part["name"], part["input"])
          when "tool_result"
            tool_result(at, part["tool_use_id"], !part["is_error"], result_text(part["content"]))
          end
        end
      end

      def result_text(content)
        content.is_a?(Array) ? content.filter_map { |c| c["text"] if c.is_a?(Hash) }.join("\n") : content.to_s
      end

      def claude_result(raw, at)
        detail = raw["result"].present? && raw["subtype"] != "success" ? raw["result"].to_s : nil
        status(at, "turn_end", "result" => raw["subtype"].to_s, "cost" => (raw["total_cost_usd"] if raw.key?("total_cost_usd")),
          "usage" => usage(raw["usage"], "cache_read_input_tokens"), "text" => detail)
      end

      def opencode_finish(raw, at)
        tokens = raw.dig("part", "tokens") || {}
        usage = { "input" => tokens["input"], "output" => tokens["output"] }
        status(at, "turn_end", "usage" => usage, "cost" => raw.dig("part", "cost"))
      end

      def codex_item(item, at)
        case item["type"]
        when "agent_message" then [ message(at, item["text"]) ]
        when "reasoning" then [ thinking(at, item["text"], "_r" => "line") ]
        when "command_execution"
          code = item["exit_code"]
          [ tool_call(at, item["id"], "command_execution", { "command" => item["command"] }, "_r" => "shell"),
            tool_result(at, item["id"], (code.nil? ? nil : code.zero?), item["aggregated_output"].to_s, "code" => code) ]
        when "file_change"
          [ tool_call(at, item["id"], "file_change", { "changes" => item["changes"] }, "_r" => "changed") ]
        when "mcp_tool_call"
          [ tool_call(at, item["id"], "#{item['server']}.#{item['tool']}", item["arguments"], "_r" => "name_only"),
            tool_result(at, item["id"], item["error"].nil?, result_text(item.dig("result", "content") || item["error"]), "_r" => "silent") ]
        else [ note(at, "item", item["type"].to_s, "_r" => "star") ]
        end
      end

      # codex's own rollout file (the herdr source): response_item lines. Its
      # event_msg lines repeat them, so only the turn's end is taken from those.
      def codex_log(raw, at)
        payload = raw["payload"].is_a?(Hash) ? raw["payload"] : {}
        case raw["type"]
        when "session_meta" then [ status(at, "session", "session" => payload["id"]) ]
        when "event_msg" then %w[task_complete turn_aborted].include?(payload["type"]) ? [ status(at, "turn_end", "result" => payload["type"]) ] : []
        when "response_item" then codex_response(payload, at)
        else []
        end
      end

      def codex_response(payload, at)
        case payload["type"]
        when "message"
          text = Array(payload["content"]).filter_map { |c| c["text"] if c.is_a?(Hash) }.join("\n")
          return [] if text.empty?

          case payload["role"]
          when "assistant" then [ message(at, text) ]
          when "user" then text.match?(/\A\s*(<(environment_context|permissions|user_instructions|user_action|turn_aborted)|# AGENTS\.md)/) ? [] : [ build("input", at, "text" => text, "_r" => "plain") ]
          else []
          end
        when "reasoning"
          text = Array(payload["summary"]).filter_map { |c| c["text"] if c.is_a?(Hash) }.join("\n")
          text.empty? ? [] : [ thinking(at, text) ]
        when "function_call", "custom_tool_call"
          input = payload["arguments"] || payload["input"]
          input = (JSON.parse(input) rescue input) if input.is_a?(String)
          [ tool_call(at, payload["call_id"], payload["name"], input) ]
        when "local_shell_call"
          [ tool_call(at, payload["call_id"] || payload["id"], "local_shell", payload["action"]) ]
        when "function_call_output", "custom_tool_call_output"
          output = payload["output"]
          parsed = output.is_a?(String) ? (JSON.parse(output) rescue nil) : output
          if parsed.is_a?(Hash) && parsed.key?("output")
            code = parsed.dig("metadata", "exit_code")
            [ tool_result(at, payload["call_id"], (code.nil? ? nil : code.zero?), parsed["output"].to_s) ]
          else
            [ tool_result(at, payload["call_id"], nil, result_text(output)) ]
          end
        else []
        end
      end

      # --- building events -----------------------------------------------------

      def build(kind, at, fields)
        clipped = {}
        fields = fields.to_h do |key, value|
          if key == "text" && value.is_a?(String) && value.length > FIELD_CHARS
            clipped[key] = value.length
            value = value[0, FIELD_CHARS]
          end
          [ key, value ]
        end
        event = { "at" => at, "kind" => kind }.merge(fields.reject { |key, value| value.nil? && key != "ok" })
        event["clipped"] = clipped if clipped.any?
        event
      end

      def message(at, text) = build("message", at, "text" => text.to_s)
      def thinking(at, text, extra = {}) = build("thinking", at, { "text" => text.to_s }.merge(extra))
      def note(at, topic, text, extra = {}) = build("note", at, { "topic" => topic, "text" => text.to_s }.merge(extra))
      def status(at, state, fields = {}) = build("status", at, { "state" => state }.merge(fields))

      # `input` is plain data; one whose JSON is over the cap becomes the
      # first FIELD_CHARS of that JSON, a string, with `clipped` saying so.
      def tool_call(at, id, name, input, extra = {})
        event = build("tool_call", at, { "id" => id, "name" => name.to_s }.merge(extra))
        json = input.to_json
        if json.length > FIELD_CHARS
          event["input"] = json[0, FIELD_CHARS]
          event["clipped"] = (event["clipped"] || {}).merge("input" => json.length)
        else
          event["input"] = input
        end
        event
      end

      def tool_result(at, id, ok, text, extra = {})
        build("tool_result", at, { "id" => id, "ok" => ok, "text" => text.to_s }.merge(extra))
      end

      def usage(raw, cached_key)
        return nil unless raw.is_a?(Hash)

        { "input" => raw["input_tokens"].to_i, "output" => raw["output_tokens"].to_i, "cached" => raw[cached_key].to_i,
          "created" => raw["cache_creation_input_tokens"].to_i }.tap { |u| u.delete("created") unless raw.key?("cache_creation_input_tokens") }
      end

      def parse(line)
        event = JSON.parse(line)
        event.is_a?(Hash) ? event : nil
      rescue JSON::ParserError, TypeError
        nil
      end

      # --- events -> transcript lines ------------------------------------------

      # The lines `paneyard attach` shows, from events (private keys still on).
      def lines(events)
        events.flat_map { |event| event_lines(event) }
      end

      def event_lines(event)
        text = case event["kind"]
        when "input" then event["_r"] == "prompt" ? "> #{event['text']}" : clip(event["text"])
        when "message" then clip(event["text"])
        when "thinking" then event["_r"] == "line" ? clip(event["text"]) : nil
        when "tool_call" then call_line(event)
        when "tool_result" then event["_r"] == "silent" ? nil : "  -> #{clip(event['text'], RESULT_LINE_CHARS)}"
        when "status" then status_line(event)
        when "note" then note_line(event)
        end
        return [] if text.to_s.empty?

        text.split("\n")
      end

      def call_line(event)
        case event["_r"]
        when "shell" then "$ #{event['input']['command']}"
        when "changed" then "* changed #{Array(event['input'] && event['input']['changes']).map { |c| c['path'] }.join(', ')}"
        when "name_only" then "* #{event['name']}"
        else "* #{event['name']} #{clip(event['clipped']&.key?('input') ? event['input'] : event['input'].to_json, INPUT_LINE_CHARS)}"
        end
      end

      def status_line(event)
        case event["state"]
        when "turn_end" then turn_line(event)
        when "exit" then "[session process exited #{event['code']}]"
        when "session"
          case event["_r"]
          when "codex" then "[codex thread #{event['session']}]"
          when "opencode" then "[opencode #{event['session']}]"
          else "[#{event['model']} session #{event['session']}]"
          end
        end
      end

      def turn_line(event)
        return "[turn process exited #{event['code']}]" if event["_r"] == "turn_process"

        if event.key?("result")
          "[turn #{event['result']}#{event['cost'] ? format(', total $%.4f', event['cost']) : ''}]#{event['text'] ? " #{event['text']}" : ''}"
        else
          usage = event["usage"] || {}
          "[turn done: #{usage['input']} in, #{usage['output']} out#{event['cost'] ? format(', $%.4f', event['cost']) : ''}]"
        end
      end

      def note_line(event)
        case event["topic"]
        when "raw" then event["text"]
        when "item" then "* #{event['text']}"
        else "[#{event['topic']}: #{event['text']}]"
        end
      end

      def clip(text, chars = LINE_CHARS)
        text = text.to_s
        text.length > chars ? "#{text[0, chars]} [...]" : text
      end
    end
  end
end
