module Orchestrator
  module Runner
    # A UTF-8 locale for the children Paneyard starts for a job (the agent
    # CLI, a headless herdr session, a command session), when the
    # environment they would get names none: a Paneyard started with no
    # LANG or LC_* (`env -i`, a bare supervisor) would otherwise hand its
    # jobs a US-ASCII locale, where Ruby, Python and many other tools refuse
    # the first character outside ASCII. An environment that sets LANG,
    # LC_ALL or LC_CTYPE is left exactly as it is.
    module Locale
      NAMES = %w[LC_ALL LC_CTYPE LANG].freeze

      module_function

      def for(env)
        return env if NAMES.any? { |name| env[name].present? }

        env.merge("LANG" => default)
      end

      # The UTF-8 locale every system of its kind has: glibc and musl have
      # C.UTF-8, macOS has en_US.UTF-8 and no C.UTF-8.
      def default
        RUBY_PLATFORM.include?("darwin") ? "en_US.UTF-8" : "C.UTF-8"
      end
    end
  end
end
