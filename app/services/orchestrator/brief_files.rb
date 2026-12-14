module Orchestrator
  # queue_run's `files`: long material a job is given beside its instructions,
  # as text files. Checked once, when the run is queued, and stored on the run
  # (runs.brief_files); the runner writes them into the job's scratch folder
  # before each of its sessions starts (Runner::Scratch.write_brief), never
  # into its worktree.
  module BriefFiles
    class Invalid < ArgumentError; end

    MAX_FILES = 50
    MAX_CHARS = 200_000
    MAX_TOTAL_CHARS = 1_000_000
    # A file name, or one directory and a file name; neither starts with a dot.
    NAME = %r{\A(?:[A-Za-z0-9_-][A-Za-z0-9._-]*/)?[A-Za-z0-9_-][A-Za-z0-9._-]*\z}
    MAX_NAME_PART = 255

    module_function

    # { name => content }, or {} for none. Raises Invalid.
    def validate!(files)
      return {} if files.nil?
      raise Invalid, "files must be an object of { \"name\": \"text content\" }" unless files.is_a?(Hash)
      raise Invalid, "files has #{files.size} files; the limit is #{MAX_FILES}" if files.size > MAX_FILES

      total = 0
      checked = files.to_h do |name, content|
        name = name.to_s
        unless name.match?(NAME) && name.split("/").all? { |part| part.length <= MAX_NAME_PART }
          raise Invalid, "files name #{name.inspect} must be a relative file name of letters, digits, '.', '-' and '_', " \
            "with at most one directory level and nothing starting with a dot"
        end
        raise Invalid, "files #{name.inspect} must be text: its content is not a string" unless content.is_a?(String)

        content = content.dup.force_encoding(Encoding::UTF_8)
        raise Invalid, "files #{name.inspect} must be text: it is not valid UTF-8" unless content.valid_encoding?
        if content.length > MAX_CHARS
          raise Invalid, "files #{name.inspect} is #{content.length} characters; the limit is #{MAX_CHARS} each"
        end

        total += content.length
        [ name, content ]
      end
      raise Invalid, "files are #{total} characters in all; the limit is #{MAX_TOTAL_CHARS}" if total > MAX_TOTAL_CHARS

      clash = checked.keys.find { |name| name.include?("/") && checked.key?(name.split("/").first) }
      raise Invalid, "files #{clash.split('/').first.inspect} is both a file and the directory of #{clash.inspect}" if clash

      checked
    end

    # [{ name:, bytes: }], for get_run and the prompt: never the contents.
    def listing(files)
      files.to_h.map { |name, content| { name:, bytes: content.bytesize } }
    end

    # The one line Paneyard adds to the caller's instructions.
    def prompt_line(files, dir)
      names = listing(files).map { |file| "`#{file[:name]}` (#{file[:bytes]} bytes)" }.join(", ")
      "Brief files, part of what you are asked (read them): in `#{dir}`: #{names}."
    end
  end
end
