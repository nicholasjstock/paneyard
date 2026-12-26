module PaneyardPlugin
  # `paneyard attach <run>` for a process-backend job: follows it without
  # stopping it, all through Paneyard's API (get_run's transcriptFrom, so a
  # job on a remote runner works the same). It prints the job's transcript
  # as it grows, its status when it changes (working, idle, finished) and
  # each new report (report_idle, or the blocked report of a stop after a denial) and denied permission note
  # as it arrives. A line typed goes to the job with send_session_message;
  # one sent while the agent is mid-turn waits in its inbox, and the view
  # says so, and again when the agent picks it up. `/takeover` hands over to
  # `paneyard takeover`; ctrl+c (or ctrl+d) detaches and leaves the job be.
  #
  # A command session (command: true) is followed the same way, its log for
  # a transcript, until it ends; it takes no input and cannot be taken over.
  class AttachView
    # The transcript shown on attaching, before following it.
    INITIAL_LINES = 40
    # SessionMessage.provenance for a message from /mcp/admin.
    OPERATOR_MESSAGE = "[Paneyard: message relayed from the operator's session]".freeze

    def initialize(client:, run_id:, workspace:, input:, out:, poll_seconds:, take_over:, command: false)
      @client = client
      @run_id = run_id
      @workspace = workspace
      @input = input
      @out = out
      @poll_seconds = poll_seconds
      @take_over = take_over
      @command = command
      @position = -INITIAL_LINES
      @status = nil
      @reports = nil
      @pending = []
      @unreachable = false
    end

    def call
      typed = Thread::Queue.new
      reader = Thread.new do
        while (line = @input.gets)
          typed << line.chomp
        end
        typed << :eof
      rescue IOError
        typed << :eof
      end
      if @command
        say dim("Attached to command #{@run_id} (#{@workspace}), following its log; ctrl+c detaches and leaves it running.")
      else
        say dim("Attached to #{@run_id} (#{@workspace}). Type a line to send it to the job; /takeover takes it over; " \
          "ctrl+c detaches and leaves it running.")
      end

      loop do
        return finished if poll == :over

        case (line = typed.pop(timeout: @poll_seconds))
        when nil then next
        when :eof then return detached
        when "/detach", "/quit" then return detached
        when "/takeover" then @command ? say(dim("(a command cannot be taken over)")) : (return @take_over.call)
        else
          next if line.strip.empty?

          @command ? say(dim("(a command takes no input)")) : send_line(line)
        end
      end
    rescue Interrupt
      detached
    ensure
      reader&.kill
    end

    private

    def poll
      run = @client.run(@run_id, workspace: @workspace, transcript_from: @position)
      @unreachable = false
      transcript = run["transcript"]
      if transcript
        Array(transcript["lines"]).each { |line| show_line(line) }
        @position = transcript["next"]
      end
      show_reports(Array(run["checkpoints"]))
      show_denials(Array(run["deniedPermissions"]))
      show_status(status_of(run, transcript))
      @status.start_with?("finished", "taken over") ? :over : nil
    rescue Client::Error => error
      say dim("(Paneyard did not answer: #{error.message}; still trying)") unless @unreachable
      @unreachable = true
      nil
    end

    def status_of(run, transcript)
      session = run["session"]
      return "finished (#{run['status']})" unless session && session["live"]
      return "taken over" if session["takenOverAt"]
      return "ended (Paneyard will mark it finished)" if @command && transcript && transcript["exited"]
      return "exited (Paneyard will mark it finished)" if transcript && transcript["exited"]

      transcript&.dig("agentStatus") || session["agentStatus"] || session["status"] || "unknown"
    end

    def show_status(status)
      say accent("── #{@run_id}: #{status} ──") if status != @status
      @status = status
    end

    # Reports already there when attaching are only counted; each one that
    # arrives afterwards is shown whole.
    def show_reports(checkpoints)
      if @reports.nil?
        newest = checkpoints.last
        say dim("#{checkpoints.size} earlier report(s); the newest: #{newest['outcome']} at #{newest['at']}") if newest
      else
        checkpoints.drop(@reports).each do |checkpoint|
          say accent("── report: #{checkpoint['outcome']} (#{checkpoint['at']}) ──")
          say checkpoint["summary"].to_s
          say accent("── end of report ──")
        end
      end
      @reports = checkpoints.size
    end

    # A denied permission question is a note, not a report; each one that
    # arrives while attached is shown (earlier ones are in get_run).
    def show_denials(denied)
      denied.drop(@denials || denied.size).each do |entry|
        say dim("(denied for now: #{entry['toolName']} #{entry['input'].to_s.squish.truncate(200)})")
      end
      @denials = denied.size
    end

    def show_line(line)
      say line
      @in_input = true if line.start_with?("> ")
      return unless @in_input && @pending.any? && line.strip == first_line(@pending.first)

      say dim("(the agent picked up your message: #{@pending.shift})")
      @in_input = false
    end

    def send_line(text)
      sent = @client.send_message(@run_id, workspace: @workspace, message: text)
      if sent["agentStatus"] == "working"
        @pending << text
        say dim("(queued: the agent is mid-turn; it gets this when the turn ends)")
      else
        say dim("(sent)")
      end
    rescue Client::Error => error
      say dim("(not sent: #{error.message})")
    end

    def first_line(text)
      text.lines.map(&:strip).reject(&:empty?).first.to_s
    end

    def detached
      say dim("Detached from #{@run_id}; it keeps running.")
      0
    end

    def finished
      if @command
        command = @client.run(@run_id, workspace: @workspace)["command"] || {}
        say dim("#{@run_id} is #{@status}#{", exit status #{command['exitStatus']}" unless command["exitStatus"].nil?}; nothing more to follow.")
        return 0
      end
      say dim("#{@run_id} is #{@status}; nothing more to follow.")
      0
    end

    def say(text)
      @out.puts(text)
    end

    def dim(text) = style(text, 2)
    def accent(text) = style(text, 36)

    def style(text, code)
      @out.tty? ? "\e[#{code}m#{text}\e[0m" : text
    end
  end
end
