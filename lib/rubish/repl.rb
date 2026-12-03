# frozen_string_literal: true

require_relative 'prompt'
require_relative 'completion'
require_relative 'history'
require_relative 'config'
require_relative 'arithmetic'
require_relative 'expansion'
require_relative 'tracing'
require_relative 'runtime'
require_relative 'shell_state'
require_relative 'execution_context'

module Rubish
  class NounsetError < StandardError; end
  # ${VAR:?msg} / ${VAR?msg} on an unset (or null) variable
  # A failed parameter expansion (`${x:?}`, `${2:=v}`); status is what a
  # non-interactive shell exits with (bash: 127, or 1 for a bad assignment)
  class ParameterExpansionError < StandardError
    attr_reader :status

    def initialize(message = nil, status: 127)
      super(message)
      @status = status
    end
  end
  class FailglobError < StandardError; end

  class REPL
    include Prompt
    include Completion
    include History
    include Config
    include Arithmetic
    include Expansion
    include Tracing
    include Runtime

    def initialize(login_shell: false, no_profile: false, no_rc: false, restricted: false, rcfile: nil, frontend: nil)
      @execute_depth = 0
      @original_termios = nil
      @proc_sub_fds = nil
      @pipestatus_from_negation = false
      # Without LANG/LC_* (e.g. when launched from launchd / a .app
      # bundle, not from a terminal), Ruby's default external encoding
      # falls back to US-ASCII, and reading user-authored files like
      # ~/.config/rubish/config or ~/.rubish_history blows up the moment
      # they contain a non-ASCII byte. Bash/zsh treat their config as
      # bytes regardless of locale; the Ruby-shell equivalent is to
      # assume UTF-8 when the locale didn't pick anything sensible.
      if Encoding.default_external == Encoding::US_ASCII
        Encoding.default_external = Encoding::UTF_8
      end
      @frontend = frontend || Frontend::Tty.new
      # Create shell state and execution context for this REPL instance
      @state = ShellState.new
      @context = ExecutionContext.new(@state)
      # Set current_state and context for backward compatibility with Builtins.xxx class method calls
      Builtins.current_state = @state
      Builtins.context = @context
      @lexer_class = Lexer
      @parser_class = Parser
      @codegen = Codegen.new
      @last_line = nil
      @last_status = 0
      @last_bg_pid = nil
      @command_number = 1
      @script_name = 'rubish'
      @positional_params = []
      @functions = {}
      @heredoc_contents = nil  # Bodies of the heredocs of the command being run, in order
      correct_inherited_pwd
      @seconds_base = Time.now  # For SECONDS variable
      @random_generator = Random.new  # For RANDOM variable
      @lineno = 1  # For LINENO variable
      @pipestatus = []  # PIPESTATUS: unset until a command has run, as in bash
      @funcname_stack = []  # For FUNCNAME array variable (function call stack)
      @rubish_lineno_stack = []  # For RUBISH_LINENO array variable (line numbers of function calls)
      @current_source_file = 'main'  # Current source file being executed (for RUBISH_SOURCE)
      @rubish_source_stack = []  # For RUBISH_SOURCE array variable (source files of function calls)
      @rubish_argc_stack = []  # For RUBISH_ARGC array variable (argument counts per call frame)
      @rubish_argv_stack = []  # For RUBISH_ARGV array variable (all arguments in call stack)
      @subshell_level = 0  # For RUBISH_SUBSHELL variable (nesting level of subshells)
      @eof_count = 0  # For IGNOREEOF variable (consecutive EOF counter)
      @last_mail_check = Time.now  # For MAIL/MAILCHECK - last time we checked for mail
      @mail_mtimes = {}  # For MAIL/MAILCHECK - hash of mail file paths to their last known mtime
      @mail_atimes = {}  # For mailwarn - hash of mail file paths to their last known atime
      @varname_fds = {}  # For {varname} redirection - maps varname to allocated FD
      @next_varname_fd = 10  # Next FD to allocate for {varname} redirections
      @bash_argv0_unset = false  # Track if BASH_ARGV0 has been unset (loses special properties)
      @readline_line = ''  # For READLINE_LINE variable (current line buffer in bind -x)
      @readline_point = 0  # For READLINE_POINT variable (cursor position in bind -x)
      @readline_mark = 0   # For READLINE_MARK variable (mark position in bind -x)
      @login_shell = login_shell  # Whether this is a login shell
      @no_profile = no_profile    # Skip profile files (--noprofile)
      @no_rc = no_rc              # Skip rc files (--norc)
      @restricted = restricted    # Start in restricted mode (-r or rbash)
      @rcfile = rcfile            # Custom RC file (--rcfile, --init-file)
      # Set the login_shell shopt option (read-only)
      @context.set_shell_option('login_shell', login_shell)
      # SHLVL - shell nesting level (stored in ENV for inheritance)
      current_shlvl = ENV['SHLVL'].to_i
      ENV['SHLVL'] = (current_shlvl + 1).to_s
      # SHELL - full pathname of the shell
      # Set to the rubish binary path if not already set or if running rubish
      set_shell_variable
      @state.executor = ->(line) { execute(line); @last_status }
      @state.last_status_setter = lambda do |status|
        @last_status = status
        @context.last_status = status if @context # generated code reads $? here
      end
      # $? as seen by a builtin: generated code and function bodies run in
      # the context, and the fast path below keeps it current too
      @state.last_status_getter = -> { @context.last_status }
      @state.script_name_getter = -> { @script_name }
      @state.script_name_setter = ->(name) { @script_name = name }
      @state.positional_params_getter = -> { @positional_params }
      @state.positional_params_setter = ->(params) { @positional_params = params }
      @state.function_checker = ->(name) { @functions.key?(name) }
      @state.function_remover = ->(name) { @functions.delete(name) }
      @state.function_lister = -> { @functions.transform_values { |v| {source: v[:source_code], file: v[:source], lineno: v[:lineno]} } }
      @state.function_getter = ->(name) { f = @functions[name]; f ? {source: f[:source_code], file: f[:source], lineno: f[:lineno]} : nil }
      @state.command_executor = ->(args) { execute_command_directly(args) }
      @state.source_file_getter = -> { @current_source_file }
      @state.source_file_setter = ->(file) { @current_source_file = file }
      @state.lineno_getter = -> { @lineno }
      @state.bash_argv0_unsetter = -> { @bash_argv0_unset = true }
      # Readline state callbacks
      @state.readline_line_getter = -> { @readline_line }
      @state.readline_line_setter = ->(line) { @readline_line = line }
      @state.readline_point_getter = -> { @readline_point }
      @state.readline_point_setter = ->(point) { @readline_point = point }
      @state.readline_mark_getter = -> { @readline_mark }
      @state.readline_mark_setter = ->(mark) { @readline_mark = mark }
      # bind -x executor: execute shell commands from key bindings
      @state.bind_x_executor = ->(command) { execute_bind_x_command(command) }
      # History callbacks
      @state.history_file_getter = -> { history_file }
      @state.history_loader = -> { load_history }
      @state.history_saver = -> { save_history }
      @state.history_appender = -> { append_history }
      # Prompt providers — bind -x's post-callback hook calls these to
      # recompute PS1/RPROMPT mid-readline, so a `cd` inside a
      # key-bound function paints with the new pwd before the next
      # render. zsh's `zle reset-prompt` equivalent, automatic.
      @state.prompt_provider = -> { prompt }
      @state.right_prompt_provider = -> { right_prompt }
      # Set up Command class to handle functions in pipelines
      Command.function_checker = ->(name) { @functions.key?(name) }
      Command.function_caller = ->(name, args) { call_function(name, args) }
      # Set up state to call functions (for compgen -F)
      @state.function_caller = ->(name, args) { call_function(name, args) }
      # zsh-style hook firer: `precmd`, `preexec`, `chpwd`, `zshexit`, etc.
      @state.zsh_hook_runner = ->(name, *args) { fire_zsh_hooks(name, *args) }
      # Source executor for autoload: source a file or execute code string
      @state.source_executor = ->(file, code = nil) {
        if code
          # Execute code string directly
          execute(code)
        elsif file
          # Source a file
          run_source([file])
        end
      }
    end

    attr_accessor :script_name, :positional_params, :functions, :lineno
    attr_reader :frontend

    def run
      # Take the terminal before anything reads it: setup_job_control may
      # move the shell into its own process group, and a read from there
      # before tcsetpgrp gets SIGTTIN and stops the shell. Keys typed in
      # the meantime wait in the terminal's input queue.
      prof('setup_job_control') { setup_job_control }
      # Start buffering stdin immediately so typed input during slow startup is preserved
      start_stdin_buffering

      begin
        prof('setup_reline') { setup_reline }
        prof('setup_signals') { setup_signals }
        prof('setup_terminal_title') { setup_terminal_title }
        Builtins.notify_terminal_of_cwd
        prof('load_history') { load_history }
        prof('setup_default_aliases') { setup_default_aliases }
        prof('load_config') { load_config }
        # Enable restricted mode AFTER startup files are sourced
        # This allows profile/rc files to set PATH and other variables
        Builtins.enable_restricted_mode if @restricted
      ensure
        # Stop buffering and inject any typed input into the first prompt
        # This is in ensure block to guarantee terminal is restored even on error
        inject_buffered_input
      end

      # Print profiling report after terminal is restored (so output isn't garbled)
      StartupProfiler.report if defined?(StartupProfiler)

      exit_code = begin
        catch(:exit) do
          loop { process_line }
        end
      rescue SignalException => e
        JobManager.instance.hang_up_all if e.signo == Signal.list['HUP']
        raise
      end
      # zsh zshexit_functions: fire on shell exit, before history save
      # so a hook that wants to write to it sees the current session.
      exit_code = run_exit_trap(exit_code)
      fire_zsh_hooks('zshexit')
      save_history
      load_logout_config
      cleanup_all_proc_subs
      exit_code
    end

    # Run the EXIT trap (if `exit` has not already) with $? set to the
    # status the shell is leaving with, and return the final status: an
    # `exit N` inside the trap replaces it, otherwise it is unchanged.
    # A nil status means a bare `exit`, i.e. the last command's status.
    def run_exit_trap(status)
      status = @last_status || 0 if status.nil?
      @last_status = status
      from_trap = catch(:exit) do
        Builtins.exit_traps
        nil
      end
      from_trap.nil? ? status : from_trap
    end

    # Helper for startup profiling
    def prof(name, &block)
      if defined?(StartupProfiler) && StartupProfiler.enabled
        StartupProfiler.measure(name, &block)
      else
        yield
      end
    end

    # Run a `stty …` command with SIGTTOU/SIGTTIN ignored across
    # the fork+exec. Ruby's `system` forks a child that inherits
    # rubish's process group; stty in that child runs tcsetattr,
    # which the macOS kernel blocks with `EIO` whenever the
    # caller's pgrp is orphaned (`jobc == 0` — no live parent in
    # a different pgrp within the same session). That's easy to
    # hit in the brief window before `setup_job_control` runs:
    # the terminal-emulator → login → bash → rubish chain can
    # leave rubish transiently parentless / unowned by any
    # foreground process group. Setting SIGTTOU/SIGTTIN to
    # SIG_IGN before the fork makes the child inherit SIG_IGN
    # (preserved across exec), which causes tcsetattr to
    # short-circuit the orphan check and just succeed. Pattern
    # mirrors `setup_job_control` / `Command#run` in this codebase.
    def run_stty(cmd)
      old_ttou = trap('TTOU', 'IGNORE')
      old_ttin = trap('TTIN', 'IGNORE')
      begin
        system(cmd)
      ensure
        trap('TTOU', old_ttou || 'DEFAULT')
        trap('TTIN', old_ttin || 'DEFAULT')
      end
    end

    # Buffer stdin input during startup so typed characters aren't lost
    def start_stdin_buffering
      return unless $stdin.tty?

      @stdin_buffer = +''
      @stdin_buffering = true

      # Save original terminal settings
      begin
        @original_termios = `stty -g`.chomp
      rescue Errno::ENOENT, IOError
        @original_termios = nil
      end

      # Put the terminal in raw mode to capture all keystrokes. This runs
      # synchronously, before the reader thread exists: done from the
      # thread it could race the restore in inject_buffered_input, and
      # whichever stty finished last would win, sometimes leaving the
      # terminal raw for the whole session.
      run_stty('stty raw -echo') if @original_termios

      # Start a thread to read stdin in non-blocking mode
      @stdin_buffer_thread = Thread.new do
        begin
          while @stdin_buffering
            # Check if input is available (with short timeout)
            if IO.select([$stdin], nil, nil, 0.05)
              begin
                char = $stdin.read_nonblock(1)
                @stdin_buffer << char if char
              rescue IO::WaitReadable, EOFError
                # No data available or EOF
              end
            end
          end
        rescue IOError, SystemCallError
          # Terminal I/O may fail (e.g., not a tty, pipe closed)
        end
      end
    end

    # Stop stdin buffering and inject buffered content into Reline
    def inject_buffered_input
      # Stop the reader thread first, so nothing touches the terminal or
      # the buffer after the settings are restored
      if @stdin_buffer_thread
        @stdin_buffering = false

        begin
          @stdin_buffer_thread.join(0.2)  # Wait briefly for thread to finish
        rescue ThreadError
          # Thread may have already terminated
        end

        begin
          @stdin_buffer_thread.kill if @stdin_buffer_thread.alive?
        rescue ThreadError
          # Thread may have already terminated
        end
        @stdin_buffer_thread = nil
      end

      # Restore terminal settings, even if no thread was started
      if @original_termios
        begin
          run_stty("stty #{@original_termios}")
        rescue Errno::ENOENT, IOError
          # stty may not be available
        end
        @original_termios = nil
      end

      # If we have buffered input, inject it into the first readline
      return if @stdin_buffer.nil? || @stdin_buffer.empty?

      buffered = @stdin_buffer.dup
      @stdin_buffer = nil

      # Handle special characters in buffered input
      # Remove any carriage returns, keep newlines for multi-command handling
      buffered.gsub!("\r", "\n")

      # If buffer contains newlines, we have complete commands to execute
      if buffered.include?("\n")
        lines = buffered.split("\n", -1)
        # Last element is the incomplete line (could be empty)
        incomplete = lines.pop

        # Execute complete lines immediately after first prompt
        @pending_commands = lines.reject(&:empty?)

        # Set up the incomplete line as initial input
        buffered = incomplete
      end

      # Use pre_input_hook to insert buffered text into first readline
      return if buffered.nil? || buffered.empty?

      @frontend.insert_text(buffered)
    end

    private

    # Apply completed lazy_load background tasks
    def apply_lazy_loads
      return unless defined?(Rubish::LazyLoader)

      executor = ->(code) { execute(code) }
      LazyLoader.apply_completed(executor)
    end

    # Drain any typeahead input that was buffered in the terminal during command execution.
    # Complete lines (terminated by enter) are queued for immediate execution.
    def drain_typeahead
      return unless $stdin.tty?
      return unless IO.select([$stdin], nil, nil, 0)

      buffer = +''
      loop do
        break unless IO.select([$stdin], nil, nil, 0)
        begin
          buffer << $stdin.read_nonblock(4096)
        rescue IO::WaitReadable, EOFError
          break
        end
      end

      return if buffer.empty?

      buffer.gsub!("\r", "\n")

      if buffer.include?("\n")
        lines = buffer.split("\n", -1)
        incomplete = lines.pop

        @pending_commands ||= []
        @pending_commands.concat(lines.reject(&:empty?))

        buffer = incomplete
      end

      return if buffer.nil? || buffer.empty?

      @frontend.insert_text(buffer)
    end

    # zsh-style PROMPT_SP: when the previous command's output didn't end
    # with a newline, the next prompt would otherwise either start
    # mid-line or (with Reline clearing the line) erase that last line.
    # The fix is the column-agnostic trick from zsh: print a visible
    # mark plus enough spaces to total exactly $COLUMNS characters, then
    # a carriage return.
    #
    # - If we were at column 1 (last output ended with \n): the mark and
    #   spaces fill the line, \r returns to column 1, the prompt
    #   overwrites everything — no visible artifact.
    # - If we were mid-line (no trailing \n): the spaces overflow and
    #   wrap to the next line, \r returns to column 1 of THAT next line,
    #   the prompt prints there, and the mark stays visible at the end
    #   of the partial output.
    #
    # `PROMPT_EOL_MARK`, if set, replaces the default "%" — pass an
    # ANSI-styled string if you want non-default coloring. Set it to
    # the empty string to disable the visible mark (the prompt still
    # gets pushed to a fresh line).
    def emit_prompt_eol_mark
      return unless $stdout.tty?

      cols = (IO.console&.winsize&.last rescue nil)
      cols = ENV['COLUMNS'].to_i if !cols || cols <= 0
      cols = 80 if cols <= 0
      return if cols < 2

      mark = ENV.fetch('PROMPT_EOL_MARK') { "\e[7m%\e[27m" }
      mark_width = mark.gsub(/\e\[[0-9;]*m/, '').length
      padding = cols - mark_width
      return if padding < 0  # mark wider than the terminal; bail

      $stdout.write(mark, ' ' * padding, "\r")
      $stdout.flush
    end

    def setup_reline
      repl = self

      @frontend.setup_completion do |input|
        result = repl.send(:complete, input)
        candidates = result.is_a?(Array) ? result : []
        candidates.map { |c| c.end_with?('/') ? c : "#{c} " }
      end

      # Set up default completions for common commands
      Builtins.setup_default_completions
      # Load inputrc configuration
      # INPUTRC environment variable specifies the inputrc file location
      # Falls back to ~/.inputrc, then ~/.config/readline/inputrc
      load_inputrc
      # Set word break characters AFTER loading inputrc to ensure / is not included
      # This enables proper path completion (e.g., cd aaa/b<TAB> completes to aaa/bbb)
      Reline.completer_word_break_characters = " \t\n\"'><=;|&{("
      # Rebind Ctrl-W to backward_kill_word which stops at non-word characters like /
      # Default em_kill_region only stops at whitespace
      Reline.core.config.add_default_key_binding_by_keymap(:emacs, [23], :backward_kill_word)
      # zsh-style push-line on ESC-Q / ESC-q: stash the in-progress
      # buffer, get a fresh prompt to interject a command, and have
      # the buffer come back on the next prompt.
      Builtins.install_push_line
      # Use autocompletion mode (fish-style inline suggestions)
      Reline.autocompletion = true

      # Set up key bindings for completion dialog navigation
      setup_completion_dialog_keybindings

      # Add abbreviated path expansion as a dialog proc
      # This expands l/r/re to lib/rubish/repl.rb inline when Tab is pressed
      setup_abbreviated_path_expansion

      # Pre-warm the zsh-fpath lookup off the hot path. The help-parser's
      # `zsh_fpath` accessor calls `zsh -c 'print -l $fpath'` lazily on its
      # first invocation, which costs ~150ms — a noticeable hit on the
      # session's first Tab. Spawning here means the cache is usually warm
      # by the time the user types their first command.
      Thread.new { Builtins.context&.zsh_fpath }
    end

    # Set terminal title to "rubish" (or custom title via RUBISH_TITLE env var)
    def setup_terminal_title
      return unless $stdout.tty?

      title = ENV['RUBISH_TITLE'] || 'rubish'
      # OSC 0 sets both window title and icon name
      # \e]0;title\a is the standard escape sequence
      print "\e]0;#{title}\a"
      $stdout.flush
    end

    public

    # Public: classify a candidate command line. Returns :ok if it
    # parses to a complete AST, :incomplete if the parser is waiting
    # for more input (e.g. `if true; then` without the matching
    # `fi`), or :error for a real syntax error. Hosts that drive
    # input directly (vs. via Reline) call this to decide whether to
    # show a PS2 continuation prompt or submit the line for
    # execution.
    def try_parse(line)
      tokens = @lexer_class.new(line).tokenize
      @parser_class.new(tokens).parse
      :ok
    rescue => e
      incomplete_command_error?(e.message) ? :incomplete : :error
    end

    # Public: tokenize a candidate command line for syntax highlighting.
    # Returns the raw Array of `Rubish::Lexer::Token` (each carries
    # `:type` and `:value`). Hosts use this to render colored input.
    # Returns an empty array on lexer failure rather than raising —
    # highlighting on a half-typed line should never crash the editor.
    def tokenize(line)
      @lexer_class.new(line).tokenize
    rescue
      []
    end

    # Public: parse a candidate command line and return the AST root
    # node, or nil if the line is empty / unparseable. Hosts use this
    # to make execution decisions ahead of time — e.g., Echoes inspects
    # the AST to decide whether the line is a single-fork command and
    # whether a per-command controlling tty (for Ctrl-C support) is
    # safe to set up.
    def parse_ast(line)
      tokens = @lexer_class.new(line).tokenize
      @parser_class.new(tokens).parse
    rescue
      nil
    end

    private

    # Check if a parse error indicates incomplete input (needs more lines)
    def incomplete_command_error?(message)
      # These patterns indicate the parser is waiting for a closing keyword/delimiter
      incomplete_patterns = [
        /Expected ['"]fi['"].*close if/,
        /Expected ['"]done['"].*close (while|until|for|select)/,
        /Expected ['"]esac['"].*close case/,
        /Expected ['"][}]['"].*close (function|lazy_load)/,
        /Expected ['"]end['"].*close (def|unless)/,
        /Expected ['"][)]?['"].*close (subshell|conditional)/,
        /Expected ['"]then['"]/,
        /Expected ['"]do['"]/,
        /Expected ['"]in['"]/,
        /Expected ['"]?\]\]?['"]?/,
        /Expected command after/,
      ]
      incomplete_patterns.any? { |pattern| message =~ pattern }
    end

    # True when a Ruby SyntaxError message indicates the parser was
    # left waiting for more input — i.e. we should prompt for / read
    # continuation lines, not give up. Care: "expecting end-of-input"
    # is NOT the same thing — that means "I'm done parsing but there's
    # stray content after". Only "unexpected end-of-input" (parser ran
    # out), "unterminated" (string/regex/heredoc), and "expecting `end'"
    # (missing the Ruby `end` keyword) mean we should ask for more.
    def ruby_input_incomplete?(message)
      return false if message.nil?

      !!(message =~ /unexpected end-of-input/ ||
         message =~ /unexpected end of file/ ||
         message =~ /unterminated/ ||
         message =~ /expecting `end'/)
    end

    # Eval a chunk of inline Ruby. If the chunk parses as incomplete
    # (e.g. an unclosed `do …` block, missing `end`, unterminated
    # string), prompt for continuation lines and retry — same UX as
    # rubish's existing shell-side multi-line collection. Sourced
    # files don't get the prompt (no TTY); they should have already
    # accumulated the full block before reaching execute().
    def run_inline_ruby(line, auto_call_lambda: false)
      if Builtins.restricted_mode?
        $stderr.puts 'rubish: restricted: cannot execute Ruby code'
        @last_status = 1
        return
      end

      collected = line.dup
      loop do
        begin
          result = @context.instance_eval(collected)
          result = result.call if auto_call_lambda && result.is_a?(Proc) && result.arity <= 0
          # `p` the eval result only for one-line interactive Ruby —
          # the IRB-style "type an expression, see its value" UX. For
          # sourced rcfiles and for multi-line blocks (where the value
          # is rarely interesting and almost always noise — `def`'s
          # symbol return, `Reline::Face.config`'s Config object, etc.),
          # stay silent.
          if !result.nil? && !@state.sourcing_file && !collected.include?("\n")
            p result
          end
          @last_status = 0
          @context.clear_exit_blocked
          return
        rescue SyntaxError => e
          if ruby_input_incomplete?(e.message) && !@state.sourcing_file
            cancelled = false
            cont = begin
              continuation_available? ? @frontend.read_continuation_line(continuation_prompt) : nil
            rescue Interrupt
              cancelled = true
              nil
            rescue StandardError
              nil
            end
            if cont.nil?
              # No continuation available. Two cases:
              #   1. User pressed Ctrl-C — they want to abandon, not
              #      hear a complaint about what they didn't finish
              #      typing. Stay silent.
              #   2. EOF, no frontend, or non-interactive context
              #      (rubish -c, scripted execute() from a test) —
              #      "incomplete" is terminal here, so emit the
              #      syntax error as the real diagnostic instead of
              #      a silent exit-1.
              $stderr.puts "rubish: #{e.message}" unless cancelled
              @last_status = 1
              return
            end
            collected = "#{collected}\n#{cont}"
            next
          end
          $stderr.puts "rubish: #{e.message}"
          @last_status = 1
          return
        rescue NameError => e
          if e.message.start_with?('uninitialized constant') && line.match?(/\A[A-Z]\w*\z/)
            # Not a Ruby constant after all: it is an unknown command
            $stderr.puts "rubish: #{line}: command not found"
            @last_status = 127
          else
            $stderr.puts "rubish: #{e.message}"
            @last_status = 1
          end
          return
        rescue StandardError => e
          $stderr.puts "rubish: #{e.message}"
          @last_status = 1
          return
        end
      end
    end

    # Whether an unfinished line can be continued by asking for more input.
    # A non-interactive shell reading a pipe, socket or file (rubish -c, a
    # script) has nothing to prompt: the command is simply unfinished, and
    # waiting on that stdin for a line would block for as long as it stays
    # open.
    # PIPESTATUS as seen by generated code (which reads it on the context)
    def set_pipestatus(statuses)
      @pipestatus = statuses
      @context.pipestatus = statuses if @context
    end

    def continuation_available?
      Builtins.interactive_mode? || !@frontend.is_a?(Frontend::Tty) || $stdin.tty?
    end

    # Collect continuation lines for multi-line commands
    def collect_continuation_lines(accumulated_lines, initial_error)
      loop do
        begin
          cont_line = continuation_available? ? @frontend.read_continuation_line(continuation_prompt) : nil
        rescue Interrupt
          puts
          return nil  # User cancelled
        end

        unless cont_line
          # EOF with the command still open: bash reports it as a syntax error
          $stderr.puts 'rubish: syntax error: unexpected end of file'
          @last_status = 2
          return nil
        end

        accumulated_lines << cont_line

        # Build full command (with newlines for lithist, semicolons otherwise)
        full_command = if Builtins.shopt_enabled?('lithist')
                         accumulated_lines.join("\n")
                       else
                         accumulated_lines.join('; ')
                       end

        # Try parsing again
        begin
          tokens = @lexer_class.new(full_command).tokenize
          ast = @parser_class.new(tokens).parse

          # Parsing succeeded - update history if cmdhist is enabled
          if Builtins.shopt_enabled?('cmdhist') && ast
            update_multiline_history(accumulated_lines)
          end

          return ast
        rescue => e
          if incomplete_command_error?(e.message)
            # Still incomplete, continue collecting
            next
          else
            # Real syntax error
            $stderr.puts "rubish: #{e.message}"
            return nil
          end
        end
      end
    end

    # Check for new mail based on MAIL/MAILPATH and MAILCHECK
    # MAIL: path to mail file to check
    # MAILPATH: colon-separated list of mail files, each optionally followed by ?message
    # MAILCHECK: interval in seconds between checks (default 60, 0 means check every prompt)
    def check_mail
      mailcheck = ENV['MAILCHECK']
      # If MAILCHECK is unset or empty, default to 60 seconds
      # If MAILCHECK is negative, disable checking
      check_interval = if mailcheck.nil? || mailcheck.empty?
                         60
                       else
                         mailcheck.to_i
                       end
      return if check_interval < 0

      # Check if enough time has passed since last check
      now = Time.now
      if check_interval > 0 && (now - @last_mail_check) < check_interval
        return
      end
      @last_mail_check = now

      # Get mail files to check
      mail_entries = parse_mail_paths

      mail_entries.each do |path, message|
        next unless File.exist?(path)
        next unless File.file?(path)
        next if File.size(path) == 0  # Empty mail file

        current_mtime = File.mtime(path)
        current_atime = File.atime(path)
        last_mtime = @mail_mtimes[path]
        last_atime = @mail_atimes[path]

        if last_mtime.nil?
          # First time seeing this file, just record times
          @mail_mtimes[path] = current_mtime
          @mail_atimes[path] = current_atime
        elsif current_mtime > last_mtime
          # File has been modified - new mail
          if message
            # Custom message from MAILPATH
            puts message
          else
            # Default message
            puts "You have new mail in #{path}"
          end
          @mail_mtimes[path] = current_mtime
          @mail_atimes[path] = current_atime
        elsif Builtins.shopt_enabled?('mailwarn')
          # mailwarn: check if mail has been read (atime > mtime and atime changed)
          if current_atime > current_mtime && (last_atime.nil? || current_atime > last_atime)
            puts "The mail in #{path} has been read"
            @mail_atimes[path] = current_atime
          end
        end
      end
    end

    # Parse MAILPATH or MAIL into list of [path, message] pairs
    def parse_mail_paths
      mailpath = ENV['MAILPATH']

      if mailpath && !mailpath.empty?
        # MAILPATH format: /path/to/mail?message:/another/path?another message
        mailpath.split(':').map do |entry|
          if entry.include?('?')
            path, message = entry.split('?', 2)
            [path, message]
          else
            [entry, nil]
          end
        end
      elsif ENV['MAIL'] && !ENV['MAIL'].empty?
        # Fall back to MAIL (single file, no custom message)
        [[ENV['MAIL'], nil]]
      else
        []
      end
    end

    def process_line
      # Check for completed background jobs
      JobManager.instance.check_background_jobs

      # Apply any completed lazy_load tasks
      apply_lazy_loads

      # Check for new mail (before prompt)
      check_mail

      # Drain any input typed during the previous command's execution.
      # Must happen before the @pending_commands check so drained commands
      # are picked up immediately without waiting for the next readline.
      drain_typeahead

      # Execute any queued commands (from startup buffering or typeahead)
      if @pending_commands && !@pending_commands.empty?
        line = @pending_commands.shift
        # Show the command as if it was typed (with prompt), then run it
        # like a typed one, so it reaches history and the hooks
        puts "#{prompt}#{line}"
        run_input_line(line)
        return
      end

      # Execute PROMPT_COMMAND before displaying prompt
      run_prompt_command

      # zsh precmd_functions: every named function runs before the prompt
      # is rendered. starship_precmd populates STATUS / DURATION here so
      # the next prompt's `$(starship prompt --status=$STATUS …)` sees them.
      fire_zsh_hooks('precmd')

      # Get the left prompt
      left_prompt = prompt

      # If the previous command's output didn't end with a newline,
      # mark the spot and force the prompt onto a fresh line. zsh's
      # PROMPT_SP / PROMPT_EOL_MARK behavior.
      #
      # Skip when the prompt itself starts with `\n` (the starship /
      # zsh-prompt-themer pattern): the prompt's leading newline already
      # gives us the fresh line, and the eol-mark would stay visible on
      # the line above instead of being overwritten — `\n` moves down,
      # it doesn't erase. With no command output, there's nothing to
      # mark; with unterminated output, the user still sees it on the
      # line above the prompt for free.
      emit_prompt_eol_mark unless left_prompt.start_with?("\n")

      # zsh push-line: decide whether this prompt is the interjection
      # prompt (blank) or a normal one that should restore a stashed
      # buffer. See Builtins#install_push_line for the full flow.
      Builtins.configure_push_line_restore

      # Don't auto-add to history; we'll do it ourselves after checking HISTCONTROL/HISTIGNORE
      line = @frontend.read_line(prompt: left_prompt, rprompt: right_prompt)
      @consecutive_read_errors = 0

      # If the user just hit ESC-Q, Reline returned the typed text but
      # we treat it as "pushed, not submitted": skip execution and
      # history-add, and let the next iteration's
      # configure_push_line_restore see the still-set pending flag.
      if Builtins.current_state&.push_line_pending
        return
      end

      unless line
        # EOF received (Ctrl+D)
        # Check IGNOREEOF variable first, then fall back to set -o ignoreeof
        ignoreeof_value = ENV['IGNOREEOF']
        if ignoreeof_value || Builtins.set_option?('ignoreeof')
          # Parse IGNOREEOF value: if set but empty or non-numeric, default to 10
          max_eof = if ignoreeof_value
                      val = ignoreeof_value.to_i
                      (ignoreeof_value.empty? || val < 0) ? 10 : val
                    else
                      10  # Default for set -o ignoreeof
                    end
          @eof_count += 1
          if @eof_count > max_eof
            puts 'exit'
            return throw(:exit, 0)
          else
            remaining = max_eof - @eof_count + 1
            puts "\nUse \"exit\" to leave the shell, or press Ctrl+D #{remaining} more time#{'s' if remaining != 1}."
            return
          end
        else
          puts 'exit'
          return throw(:exit, 0)
        end
      end

      run_input_line(line)
    rescue Interrupt
      # Frontend::Tty's CtrlCEcho prepend already wrote `^C` next to
      # the user's input and Reline's handle_interrupted already
      # scrolled the cursor down a line. Nothing to do here — the next
      # loop iteration paints a clean prompt with an empty buffer.
    rescue Errno::EIO => e
      handle_read_error(e)
    rescue => e
      puts "rubish: #{e.message}"
    end

    # Reading from the terminal fails with EIO when the shell is not its
    # foreground process group (a job took it and did not give it back) or
    # when the terminal is gone. Take the terminal back and retry a few
    # times; if that does not help, exit instead of spinning on the prompt.
    MAX_CONSECUTIVE_READ_ERRORS = 3

    def handle_read_error(error)
      @consecutive_read_errors = (@consecutive_read_errors || 0) + 1
      Terminal.set_foreground(Process.getpgrp) if Terminal.tty?
      return if @consecutive_read_errors < MAX_CONSECUTIVE_READ_ERRORS

      $stderr.puts "rubish: read error: #{error.message}"
      throw(:exit, @last_status || 0)
    end

    # Run one line of input: history, PS0, hooks, then execution. Used for
    # lines read at the prompt and for lines queued as typeahead alike.
    def run_input_line(line)
      ignore_history = line.start_with?(' ')
      line = line.strip
      return if line.empty?

      # Reset EOF counter when user types a command
      @eof_count = 0

      # Expand history BEFORE adding to history (so !! doesn't expand to itself)
      expanded_line, was_expanded, failed = expand_history(line)
      return if failed
      return unless expanded_line

      # histverify: if history expansion occurred, let user verify before executing
      if was_expanded && (Builtins.shopt_enabled?('histverify') || Builtins.zsh_option_enabled?('hist_verify'))
        # Pre-fill the expanded command for user to verify/edit
        @frontend.insert_text(expanded_line)
        return  # Don't execute, let user verify on next prompt
      end

      # Print expanded command if history expansion occurred
      puts expanded_line if was_expanded

      # Add the EXPANDED command to history (like bash does)
      add_to_history(expanded_line, started_with_space: ignore_history)

      # Print PS0 before executing command (bash 4.4+ feature)
      print_ps0

      # zsh preexec_functions: fires after the line is read but before
      # it executes. Each function receives the command string as $1.
      # starship_preexec captures the start time here.
      fire_zsh_hooks('preexec', expanded_line)

      @last_line = expanded_line
      execute(expanded_line, skip_history_expansion: true)

      # checkwinsize: update LINES and COLUMNS after each command
      check_window_size if Builtins.shopt_enabled?('checkwinsize')

      # onecmd: exit after reading and executing one command
      throw(:exit, @last_status || 0) if Builtins.set_option?('t')
    end

    # Execute a shell command from bind -x key binding
    # This is called from within Reline's key handling, so we need to be careful
    # about terminal state and output
    def execute_bind_x_command(command)
      begin
        # Execute the command using the same mechanism as regular commands
        # but skip history expansion and recording
        line = Builtins.expand_alias(command)
        line = expand_tilde(line)

        # Strip comments if enabled
        if Builtins.shopt_enabled?('interactive_comments')
          line = strip_comment(line)
          return if line.empty?
        end

        tokens = Lexer.new(line).tokenize
        return if tokens.empty?

        ast = Parser.new(tokens).parse
        return unless ast

        # Check for user-defined functions (like normal execute does)
        if ast.is_a?(AST::Command) && @functions.key?(ast.name)
          expanded_args = expand_args_for_builtin(ast.args)
          call_function(ast.name, expanded_args)
          return
        end

        # Generate and execute code using eval_in_context which handles
        # running Command objects and function calls with redirects
        code = Codegen.new.generate(ast)
        eval_in_context(code)
      rescue Interrupt
        # User interrupted the command
        puts
      rescue SyntaxError, StandardError => e
        $stderr.puts "bind -x: #{e.message}"
      end

      # Redraw the prompt - Reline will handle this when we return
    end

    # Apply prefix env assignments (e.g. `IFS= read`) to ENV for the duration of
    # the block, restoring after. Lets in-process builtins see the temp env.
    # The prefix assignments of a command (`x=1 cmd`), values expanded
    def prefix_env_vars(env_assignments)
      Array(env_assignments).to_h do |assignment|
        k, v = assignment.split('=', 2)
        [k, expand_assignment_value(v || '')]
      end
    end

    def with_prefix_env(env_assignments)
      with_prefix_env_vars(prefix_env_vars(env_assignments)) { yield }
    end

    def with_prefix_env_vars(vars)
      return yield if vars.empty?

      Builtins.with_temporary_vars(vars) { yield }
    end

    def execute(line, skip_history_expansion: false)
      @current_line = line # the text a job started from this line is listed with
      # Outermost call only: anything left open by the previous command's
      # process substitutions is no longer needed once the next one starts
      @execute_depth = (@execute_depth || 0) + 1
      cleanup_all_proc_subs if @execute_depth == 1

      # verbose: print input lines as read (before any processing)
      $stderr.puts line if Builtins.set_option?('v')

      unless skip_history_expansion
        original_line = line
        line, expanded, failed = expand_history(line)

        # histreedit: if history expansion failed, reload line for editing
        if failed && Builtins.shopt_enabled?('histreedit')
          @frontend.insert_text(original_line)
          return
        end

        return unless line

        # Print expanded command if history expansion occurred
        puts line if expanded
      end

      line = Builtins.expand_alias(line)
      line = expand_tilde(line)

      # interactive_comments: strip comments (text after unquoted #)
      if Builtins.shopt_enabled?('interactive_comments')
        line = strip_comment(line)
        return if line.empty?
      end

      # BASH_COMMAND is the command being executed; while a trap runs it
      # stays the command that triggered the trap
      @state.bash_command = line if @state.current_trapsig.to_s.empty?

      # Check if input looks like a Ruby expression (starts with capital letter)
      # UNIX commands rarely start with capitals, but Ruby constants/classes do
      # Exclude shell variable assignments (Var=value, Var+=value, Var[n]=value):
      # an identifier directly followed by a single `=` is shell syntax
      if line =~ /\A[A-Z]/ && line !~ /\A[A-Za-z_][A-Za-z0-9_]*(\[[^\]]*\])?\+?=([^=]|\z)/
        return run_inline_ruby(line)
      end

      # Check if input is a Ruby lambda literal (-> { ... } or ->(args) { ... })
      if line =~ /\A->/
        return run_inline_ruby(line, auto_call_lambda: true)
      end

      # Check for array assignment before tokenizing (arr=(a b c) pattern)
      if (array_assignments = extract_array_assignments(line))
        @last_status = handle_bare_assignments(array_assignments) ? 0 : 1
        Builtins.clear_exit_blocked  # checkjobs: non-exit command resets flag
        return
      end

      # Variable expansion now happens at runtime in generated Ruby code
      # If the input has heredoc bodies in it (a -c string, a script, eval),
      # take them out before lexing so they are not tokenized as commands,
      # and queue them for the heredocs in order
      lex_line = line
      if line.include?("\n") && @heredoc_contents.nil? && line.match?(HEREDOC_OPERATOR)
        lex_line, @heredoc_contents = extract_heredocs_from_string(line)
      end

      # Handle multi-line commands (cmdhist): collect continuation lines if parse fails
      accumulated_lines = [lex_line]
      tokens = @lexer_class.new(lex_line).tokenize

      # Restricted mode: block Ruby literal tokens (blocks, conditions, arrays)
      if Builtins.restricted_mode? && tokens.any? { |t| %i[BLOCK RUBY_CONDITION ARRAY].include?(t.type) }
        $stderr.puts 'rubish: restricted: cannot execute Ruby code'
        @last_status = 1
        return
      end

      begin
        ast = @parser_class.new(tokens).parse
      rescue => e
        # Check if this is an incomplete command that needs more input.
        # `sourcing_file` is set by `source` and `eval` — the full input
        # is already in memory there, and reading more from stdin would
        # render the PS2 prompt mid-script and block the script's progress
        # on whatever the user happens to type next.
        if incomplete_command_error?(e.message) && !@state.sourcing_file
          # Prompt for continuation lines until parsing succeeds
          ast = collect_continuation_lines(accumulated_lines, e)
          return unless ast  # User cancelled (Ctrl+C) or error
        elsif incomplete_command_error?(e.message)
          # The sourced text is all there is, so the command is unfinished
          @last_status = 2
          raise ShellSyntaxError, 'syntax error: unexpected end of file'
        else
          # A real syntax error: $? is 2, and callers that run without a
          # prompt loop (rubish -c, scripts) see a ShellSyntaxError
          @last_status = 2
          raise ShellSyntaxError, e.message
        end
      end
      return unless ast

      # noexec: parse but don't execute (except 'set' to allow disabling noexec)
      if Builtins.set_option?('n')
        # Allow 'set' command through so we can turn noexec off
        unless ast.is_a?(AST::Command) && ast.name == 'set'
          @last_status = 0
          return
        end
      end

      # Each heredoc takes the next queued body, or reads one from the
      # frontend; the bodies are then baked into the generated code, so a
      # function keeps its heredoc text after this command is over
      heredocs = find_heredocs(ast)
      heredoc_contents = heredocs.map do |heredoc|
        @heredoc_contents&.shift || collect_heredoc_content(heredoc.delimiter, heredoc.strip_tabs)
      end
      if heredocs.any? && !line.include?("\n")
        update_history_with_heredoc(line, heredocs.first.delimiter, heredoc_contents.first)
      end

      # Check for bare variable assignment (VAR=value or VAR=value VAR2=value2 ...)
      if ast.is_a?(AST::Command) && bare_assignment?(ast.name) && ast.args.all? { |a| bare_assignment?(a) }
        # Status is that of the last command substitution in the values, or 0
        @last_subst_status = nil
        ok = handle_bare_assignments([ast.name] + ast.args)
        @last_status = ok ? (@last_subst_status || 0) : 1
        set_pipestatus([@last_status])
        @command_number += 1
        # Note: bare assignments don't increment LINENO (bash behavior)
        Builtins.clear_exit_blocked  # checkjobs: non-exit command resets flag
        # `x=$(false)` fails like any command: ERR trap and errexit apply
        run_err_trap_if_failed
        check_errexit
        return
      end

      # Check for builtins (simple command only)
      if ast.is_a?(AST::Command) && Builtins.builtin?(ast.name) && !user_function?(ast.name)
        builtin_name = ast.name
        begin
          # Expand variables in args for builtins
          expanded_args = expand_args_for_builtin(ast.args)
          env_vars = prefix_env_vars(ast.env)
          announce_words(builtin_name, expanded_args, env_vars)

          # Run DEBUG trap before command
          Builtins.debug_trap
          # Temp env prefix (e.g. `IFS= read`) must reach in-process builtins.
          result = with_prefix_env_vars(env_vars) { Builtins.run(builtin_name, expanded_args) }
          cleanup_proc_subs # `echo <(cmd)`: the builtin is done with the pipe
          Builtins.set_var('_', (expanded_args.last || builtin_name).to_s)
          @last_status = result.is_a?(ExitStatus) ? result.exitstatus : (result ? 0 : 1)
          @context.last_status = @last_status
          set_pipestatus([@last_status])
          run_err_trap_if_failed
          check_errexit
        rescue NounsetError
          @last_status = 1
          set_pipestatus([@last_status])
          throw(:exit, 1) if Builtins.set_option?('u')
        rescue FailglobError
          @last_status = 1
          set_pipestatus([@last_status])
          throw(:exit, 1) unless Builtins.interactive_mode? # fatal in a script or -c string (bash)
        ensure
          @command_number += 1
          @lineno += 1
          # checkjobs: non-exit/logout commands reset the flag
          Builtins.clear_exit_blocked unless %w[exit logout].include?(builtin_name)
        end
        return
      end

      # Check for autoloaded functions that need to be loaded
      if ast.is_a?(AST::Command) && Builtins.autoload_pending?(ast.name)
        Builtins.load_autoload_function(ast.name)
      end

      # Check for user-defined functions (simple command only)
      if ast.is_a?(AST::Command) && @functions.key?(ast.name)
        begin
          expanded_args = expand_args_for_builtin(ast.args)
          env_vars = prefix_env_vars(ast.env)
          announce_words(ast.name, expanded_args, env_vars)

          # Run DEBUG trap before function call
          Builtins.debug_trap
          # `VAR=value f`: the assignment is in effect inside the function
          @last_status = with_prefix_env_vars(env_vars) { call_function(ast.name, expanded_args) }.exitstatus
          @context.last_status = @last_status
          set_pipestatus([@last_status])
          # A failing call runs the ERR trap here, at the call site; inside the
          # function it ran only with errtrace
          run_err_trap_if_failed
          check_errexit
        rescue NounsetError
          @last_status = 1
          set_pipestatus([@last_status])
          throw(:exit, 1) if Builtins.set_option?('u')
        rescue FailglobError
          @last_status = 1
          set_pipestatus([@last_status])
          throw(:exit, 1) unless Builtins.interactive_mode? # fatal in a script or -c string (bash)
        ensure
          @command_number += 1
          @lineno += 1
          Builtins.clear_exit_blocked  # checkjobs: non-exit command resets flag
        end
        return
      end

      # autocd: if command is a directory and autocd is enabled, cd to it
      if ast.is_a?(AST::Command) && ast.args.empty? && Builtins.shopt_enabled?('autocd')
        dir = expand_single_arg(ast.name)
        if File.directory?(dir)
          result = Builtins.run('cd', [dir])
          @last_status = result ? 0 : 1
          set_pipestatus([@last_status])
          @command_number += 1
          @lineno += 1
          Builtins.clear_exit_blocked  # checkjobs: non-exit command resets flag
          return
        end
      end

      code = Codegen.new(heredoc_contents: heredoc_contents).generate(ast)
      result = eval_in_context(code)

      # Special handling for exec with redirections
      if result.is_a?(Command) && result.name == 'exec'
        handle_exec_command(result)
      else
        @last_status = extract_exit_status(result)
      end
      @command_number += 1
      @lineno += 1
      Builtins.clear_exit_blocked  # checkjobs: non-exit command resets flag
      check_errexit
    rescue NounsetError
      # Unbound variable error when set -u is enabled
      @last_status = 1
      throw(:exit, 1) if Builtins.set_option?('u')
    rescue ArithmeticEvaluator::Error => e
      # Bad arithmetic: report it, fail the command, keep going (bash does too)
      $stderr.puts "rubish: #{e.message}"
      @last_status = 1
    rescue ParameterExpansionError => e
      # ${VAR:?msg}: like bash, report it and exit a non-interactive shell
      $stderr.puts "rubish: #{e.message}"
      @last_status = 1
      throw(:exit, e.status) unless Builtins.interactive_mode?
    rescue FailglobError
      # Glob pattern matched nothing with failglob enabled: fatal in a script
      # or -c string (bash)
      @last_status = 1
      throw(:exit, 1) unless Builtins.interactive_mode?
    ensure
      @execute_depth -= 1
      # The outermost command is over: its process substitutions are too
      cleanup_all_proc_subs if @execute_depth == 0
      @heredoc_contents = nil if @execute_depth == 0
    end

    # Process substitutions are registered on whichever object evaluated
    # the <(...): the execution context for generated code, the REPL for
    # builtin fast paths
    def cleanup_all_proc_subs
      cleanup_proc_subs
      @context&.cleanup_proc_subs
    end

    # Functions shadow builtins (bash semantics), including ones that are
    # still waiting to be autoloaded
    def user_function?(name)
      @functions.key?(name) || Builtins.autoload_pending?(name)
    end

    def check_errexit
      return if @last_status == 0

      # Exit if errexit is set and last command failed
      # Note: ERR trap is run in __run_cmd at command execution time
      if Builtins.set_option?('e')
        throw(:exit, @last_status)
      end
    end

    def execute_command_directly(args)
      # Execute a command directly without checking functions or aliases
      # This is used by the 'command' builtin to bypass functions
      return true if args.empty?

      name = args.first
      cmd_args = args[1..] || []

      # Check if it's a builtin first
      if Builtins.builtin?(name)
        Builtins.run(name, cmd_args)
      else
        # Run as external command, skipping function lookup
        cmd = Command.new(name, *cmd_args, skip_functions: true)
        cmd.run
        @last_status = ExitStatus.code_of(cmd.status)
        ExitStatus.new(@last_status)
      end
    end

    def call_function(name, args)
      func_info = @functions[name]
      return ExitStatus.new(1) unless func_info

      # Check FUNCNEST limit
      funcnest = Builtins.get_var('FUNCNEST') # a shell variable, exported or not
      if funcnest && !funcnest.empty?
        max_depth = funcnest.to_i
        if max_depth > 0 && @funcname_stack.length >= max_depth
          $stderr.puts Builtins.format_error("maximum function nesting level exceeded (#{max_depth})", command: name)
          @last_status = 1
          return ExitStatus.new(1)
        end
      end

      # Extract block and source from function info
      func_block = func_info[:block]
      func_source = func_info[:source]

      # Push function name onto FUNCNAME stack, line number onto RUBISH_LINENO stack, source onto RUBISH_SOURCE stack
      # Record the frame for `caller`: where this call was made, and by whom
      Builtins.push_call_frame(@lineno, @funcname_stack.first || 'main', @current_source_file || 'main')
      @funcname_stack.unshift(name)
      @rubish_lineno_stack.unshift(@lineno)
      @rubish_source_stack.unshift(func_source)
      # Push argument count onto RUBISH_ARGC stack, and args onto RUBISH_ARGV stack
      @rubish_argc_stack.unshift(args.length)
      # BASH_ARGV stores args with last arg at top of stack (index 0)
      # Iterating forward and unshifting gives us: args[0], args[1], args[2] -> [args[2], args[1], args[0]]
      args.each { |arg| @rubish_argv_stack.unshift(arg) }

      # Save current positional params and set new ones
      saved_params = @positional_params
      @positional_params = args
      # Sync positional params to context so function body can access them
      @context.instance_variable_set(:@positional_params, @positional_params)

      # Push a new local scope for this function
      Builtins.push_local_scope

      # Set local variables from named parameters (Ruby-style def)
      if func_info[:params]
        func_info[:params].each_with_index do |param_name, i|
          if param_name.start_with?('*')
            # Splat param: capture all remaining args as array
            splat_name = param_name[1..]
            Builtins.set_array(splat_name, args[i..] || [])
          else
            Builtins.set_local_from_param(param_name, args[i] || '')
          end
        end
      end

      # If errtrace is not set, ERR trap is not inherited by functions
      saved_err_trap = nil
      unless Builtins.set_option?('E')
        saved_err_trap = Builtins.save_and_clear_err_trap
      end

      # If functrace is not set, DEBUG/RETURN traps are not inherited by functions
      saved_functrace_traps = nil
      unless Builtins.set_option?('T')
        saved_functrace_traps = Builtins.save_and_clear_functrace_traps
      end

      begin
        # The loops around the call do not enclose the function's body (bash)
        saved_loop_depth = Builtins.loop_depth
        Builtins.loop_depth = 0
        return_code = catch(:return) do
          begin
            result = func_block.call
            extract_exit_status(result)
          rescue LocalJumpError
            @context.last_status
          end
        end
        @last_status = return_code
        ExitStatus.new(return_code)
      ensure
        Builtins.loop_depth = saved_loop_depth
        # Run RETURN trap before leaving function (if functrace is on, trap exists)
        Builtins.return_trap

        # Restore ERR trap if we cleared it
        Builtins.restore_err_trap(saved_err_trap) if saved_err_trap

        # Restore DEBUG/RETURN traps if we cleared them
        Builtins.restore_functrace_traps(saved_functrace_traps) if saved_functrace_traps

        # Pop local scope and restore variables
        Builtins.pop_local_scope
        @positional_params = saved_params
        # Sync restored params back to context
        @context.instance_variable_set(:@positional_params, @positional_params)

        # Pop function name from FUNCNAME stack, line number from RUBISH_LINENO stack, source from RUBISH_SOURCE stack
        @funcname_stack.shift
        Builtins.pop_call_frame
        @rubish_lineno_stack.shift
        @rubish_source_stack.shift
        # Pop argument count from RUBISH_ARGC stack, and corresponding args from RUBISH_ARGV stack
        argc = @rubish_argc_stack.shift || 0
        argc.times { @rubish_argv_stack.shift }
      end
    end


    def eval_in_context(code)
      # Sync REPL state to context before eval
      @context.last_status = @last_status
      @context.last_bg_pid = @last_bg_pid
      @context.lineno = @lineno
      @context.pipestatus = @pipestatus
      @context.functions = @functions
      @context.instance_variable_set(:@positional_params, @positional_params)
      @context.instance_variable_set(:@argv0, @script_name)
      @context.instance_variable_set(:@script_name, @script_name)
      @context.instance_variable_set(:@funcname_stack, @funcname_stack)
      @context.instance_variable_set(:@rubish_lineno_stack, @rubish_lineno_stack)
      @context.instance_variable_set(:@rubish_source_stack, @rubish_source_stack)
      @context.instance_variable_set(:@rubish_argc_stack, @rubish_argc_stack)
      @context.instance_variable_set(:@rubish_argv_stack, @rubish_argv_stack)
      @context.instance_variable_set(:@current_line, @current_line)
      @context.instance_variable_set(:@current_source_file, @current_source_file)
      @context.instance_variable_set(:@command_number, @command_number)
      @context.instance_variable_set(:@seconds_base, @seconds_base)
      @context.instance_variable_set(:@random_generator, @random_generator)
      @context.instance_variable_set(:@bash_argv0_unset, @bash_argv0_unset)
      @context.subshell_level = @subshell_level

      # `exit` (and errexit) throw :exit straight through this eval; keep $?
      # current so whoever catches the throw reports the right status
      @context.instance_variable_set(:@last_subst_status, nil)
      eval_completed = false
      begin
        result = @context.instance_eval(code)
        eval_completed = true
      ensure
        @last_status = @context.last_status unless eval_completed
      end
      # A command __run_cmd already ran (the last of a list) was announced there
      announce_command(result) unless result.respond_to?(:ran?) && result.ran?
      if result.is_a?(Command) && result.name == 'exec'
        # Don't auto-run exec - it's handled specially in execute method
        # to support redirections without command replacement
        result
      elsif result.is_a?(Command) && @functions.key?(result.name)
        # Call user-defined function, handling redirects
        call_function_with_redirects(result)
        set_pipestatus([@last_status])
      elsif result.is_a?(Command) && bare_assignment?(result.name) && result.args.all? { |a| bare_assignment?(a) }
        # Handle bare variable assignments (e.g., x=$(echo hello) after expansion).
        # The substitutions already ran in the context; take the last one's status.
        ok = handle_bare_assignments([result.name] + result.args)
        @last_status = ok ? (@context.instance_variable_get(:@last_subst_status) || 0) : 1
        set_pipestatus([@last_status])
      elsif result.is_a?(Command) && !@functions.key?(result.name) &&
            (PROCESS_BUILTINS.include?(result.name) ||
             (Builtins.builtin?(result.name) && !result.stdout && !result.stderr))
        # A process builtin with redirections (`cd dir > /dev/null`) reaches
        # here as a Command; it must run in this process, not in a fork
        success = __run_process_builtin(result)
        @last_status = success.is_a?(ExitStatus) ? success.exitstatus : (success ? 0 : 1)
        set_pipestatus([@last_status])
        # Hand back the status, not the unrun Command, so execute keeps it
        result = ExitStatus.new(@last_status)
      elsif result.is_a?(Command) || result.is_a?(Pipeline) || result.is_a?(Subshell) || result.is_a?(HeredocCommand)
        # Run by __run_cmd already: the ERR trap ran there
        handled = result.respond_to?(:ran?) && result.ran?
        result.run
        # Update PIPESTATUS array
        if result.respond_to?(:status)
          @last_status = ExitStatus.code_of(result.status)
          if result.is_a?(Pipeline) && result.statuses
            @pipestatus = result.statuses.map { |s| ExitStatus.code_of(s) }
          else
            set_pipestatus([@last_status])
          end
          run_err_trap_if_failed unless handled
        end
      end

      # Sync context state back to REPL
      @seconds_base = @context.instance_variable_get(:@seconds_base)
      @random_generator = @context.instance_variable_get(:@random_generator)
      @last_bg_pid = @context.last_bg_pid

      result
    end

    # Fire each function in the `<name>_functions` zsh-style array. The
    # array is populated by `add-zsh-hook NAME FUNC` (see Builtins). The
    # last command's exit status is preserved across the hook calls so
    # prompt expansion still sees the original `$?` (matching zsh —
    # individual hooks that care about `$?` save it themselves on entry).
    def fire_zsh_hooks(short_name, *args)
      arr = Builtins.get_array("#{short_name}_functions")
      return if arr.nil? || arr.empty?
      saved_status = @last_status
      saved_pipestatus = @pipestatus
      # Hook bodies read `$?` and `${pipestatus[@]}` via the execution
      # context, not directly via @last_status. Sync explicitly — at
      # this point call_function bypasses eval_in_context, which is
      # what normally pushes these values across.
      @context.last_status = @last_status
      @context.pipestatus = @pipestatus
      arr.each do |fname|
        next unless @functions.key?(fname)
        begin
          call_function(fname, args)
        rescue => e
          $stderr.puts "rubish: #{short_name}: #{fname}: #{e.message}"
        end
      end
      @last_status = saved_status
      @pipestatus = saved_pipestatus
    end

    def call_function_with_redirects(cmd)
      # Set up redirects if present
      saved_stdout = nil
      saved_stdin = nil

      begin
        if cmd.stdout
          saved_stdout = $stdout.dup
          $stdout.reopen(cmd.stdout)
        end
        if cmd.stdin
          saved_stdin = $stdin.dup
          $stdin.reopen(cmd.stdin)
        end

        status = call_function(cmd.name, cmd.args)
        @last_status = status.exitstatus
        status
      ensure
        if saved_stdout
          $stdout.reopen(saved_stdout)
          saved_stdout.close
          cmd.stdout.close unless cmd.stdout.closed?
        end
        if saved_stdin
          $stdin.reopen(saved_stdin)
          saved_stdin.close
          cmd.stdin.close unless cmd.stdin.closed?
        end
      end
    end

    # Ruby methods for builtins - usable in blocks
    def echo(*args)
      Builtins.echo(args.map(&:to_s))
    end

    def printf(*args)
      Builtins.printf(args.map(&:to_s))
    end

    # Allocate a new FD number for {varname} redirection
    def allocate_varname_fd
      fd = @next_varname_fd
      @next_varname_fd += 1
      # Skip over any FDs that are already in use
      while @varname_fds.values.any? { |info| info[:fd] == @next_varname_fd }
        @next_varname_fd += 1
      end
      fd
    end

    # Perform redirection with allocated FD
    def display_select_menu(items)
      # Calculate column width for nice formatting
      max_len = items.map(&:length).max || 0
      num_width = items.length.to_s.length

      # The menu goes to stderr, like the PS3 prompt (bash)
      items.each_with_index do |item, i|
        $stderr.puts "#{(i + 1).to_s.rjust(num_width)}) #{item}"
      end
    end

    # Expand abbreviated path: l/r/repl.rb -> lib/rubish/repl.rb
    def expand_abbreviated_path(path)
      Builtins.expand_abbreviated_path(path)
    end

    # Apply GLOBIGNORE filtering to glob results
    # GLOBIGNORE is a colon-separated list of patterns to exclude
    def apply_globignore(matches)
      globignore = Builtins.get_var('GLOBIGNORE')
      return matches if globignore.nil? || globignore.empty?

      patterns = globignore.split(':').reject(&:empty?)
      return matches if patterns.empty?

      # Always filter out . and .. when GLOBIGNORE is set
      matches = matches.reject { |m| m == '.' || m == '..' || m.end_with?('/.') || m.end_with?('/..') }

      # Filter matches against GLOBIGNORE patterns
      matches.reject do |match|
        basename = File.basename(match)
        patterns.any? do |pattern|
          File.fnmatch?(pattern, basename, File::FNM_DOTMATCH) ||
            File.fnmatch?(pattern, match, File::FNM_DOTMATCH)
        end
      end
    end

    # Apply GLOBSORT sorting to glob results
    # GLOBSORT controls the sort order of glob expansion results
    # Values: name (default), size, mtime, atime, ctime, blocks, extension, nosort
    # Prefix with - for reverse order (e.g., -size for largest first)
    def apply_globsort(matches)
      return matches if matches.empty?

      globsort = ENV['GLOBSORT']
      # Default is alphabetical sort by name
      return matches.sort if globsort.nil? || globsort.empty? || globsort == 'name'

      # Check for reverse flag
      reverse = globsort.start_with?('-')
      sort_type = reverse ? globsort[1..] : globsort

      sorted = case sort_type
               when 'name'
                 matches.sort
               when 'nosort', 'none'
                 matches  # No sorting, return as-is from readdir
               when 'size'
                 matches.sort_by { |f| File.exist?(f) ? File.size(f) : 0 }
               when 'mtime'
                 matches.sort_by { |f| File.exist?(f) ? File.mtime(f) : Time.at(0) }
               when 'atime'
                 matches.sort_by { |f| File.exist?(f) ? File.atime(f) : Time.at(0) }
               when 'ctime'
                 matches.sort_by { |f| File.exist?(f) ? File.ctime(f) : Time.at(0) }
               when 'blocks'
                 matches.sort_by { |f| File.exist?(f) ? (File.stat(f).blocks rescue 0) : 0 }
               when 'extension'
                 matches.sort_by { |f| [File.extname(f).downcase, f.downcase] }
               when 'numeric'
                 # Numeric sort: extract numbers from filenames and sort numerically
                 # file1.txt < file2.txt < file10.txt (not file1 < file10 < file2)
                 matches.sort_by { |f| numeric_sort_key(f) }
               else
                 # Unknown sort type, fall back to name sort
                 matches.sort
               end

      reverse ? sorted.reverse : sorted
    end

    # Generate a sort key for numeric sorting
    # Splits filename into alternating text/number parts for natural sorting
    # "file10.txt" -> ["file", 10, ".txt"] so file2 < file10
    def numeric_sort_key(filename)
      # Split into alternating non-digit and digit parts
      parts = filename.scan(/\D+|\d+/)
      parts.map do |part|
        if part =~ /^\d+$/
          # Pad numbers to ensure proper numeric comparison
          part.to_i
        else
          part.downcase
        end
      end
    end

    # POSIX character class mappings for glob patterns
    # These map [:classname:] to equivalent character sets
    POSIX_CHAR_CLASSES = {
      'alnum' => 'a-zA-Z0-9',
      'alpha' => 'a-zA-Z',
      'ascii' => '\x00-\x7F',
      'blank' => ' \t',
      'cntrl' => '\x00-\x1F\x7F',
      'digit' => '0-9',
      'graph' => '!-~',           # printable chars except space (ASCII 33-126)
      'lower' => 'a-z',
      'print' => ' -~',           # printable chars including space (ASCII 32-126)
      'punct' => '!-/:-@\\[-`{-~', # punctuation characters
      'space' => ' \t\n\r\f\v',
      'upper' => 'A-Z',
      'word' => 'a-zA-Z0-9_',
      'xdigit' => '0-9A-Fa-f'
    }.freeze

    def expand_posix_classes(pattern)
      # Expand POSIX character classes in bracket expressions
      # e.g., [[:digit:]] -> [0-9], [[:alpha:][:digit:]] -> [a-zA-Z0-9]
      return pattern unless pattern.include?('[:') || pattern.include?('[.') || pattern.include?('[=')

      result = +''
      i = 0
      while i < pattern.length
        if pattern[i] == '['
          # Find the end of this bracket expression
          bracket_start = i
          j = i + 1

          # Handle negation
          j += 1 if j < pattern.length && (pattern[j] == '!' || pattern[j] == '^')
          # Handle literal ] at start
          j += 1 if j < pattern.length && pattern[j] == ']'

          # Find the closing ] while skipping POSIX class brackets
          while j < pattern.length
            if pattern[j] == '[' && j + 1 < pattern.length && pattern[j + 1] == ':'
              # This is a POSIX class [:...:] - find its end
              end_pos = pattern.index(':]', j + 2)
              if end_pos
                j = end_pos + 2
              else
                j += 1
              end
            elsif pattern[j] == '[' && j + 1 < pattern.length && (pattern[j + 1] == '.' || pattern[j + 1] == '=')
              # Collating symbol [.x.] or equivalence class [=x=] - skip to its end
              close = pattern[j + 1] == '.' ? '.]' : '=]'
              end_pos = pattern.index(close, j + 2)
              j = end_pos ? end_pos + 2 : j + 1
            elsif pattern[j] == ']'
              # Found the closing bracket
              break
            else
              j += 1
            end
          end

          if j < pattern.length && pattern[j] == ']'
            # Extract bracket expression and expand POSIX classes
            bracket_expr = pattern[bracket_start..j]
            expanded = expand_posix_in_bracket(bracket_expr)
            result << expanded
            i = j + 1
          else
            result << pattern[i]
            i += 1
          end
        else
          result << pattern[i]
          i += 1
        end
      end
      result
    end

    def expand_posix_in_bracket(bracket_expr)
      # Expand POSIX classes within a bracket expression
      # [[:digit:]] -> [0-9]
      # [[:alpha:][:digit:]] -> [a-zA-Z0-9]
      # [^[:digit:]] -> [^0-9]
      # [a[:digit:]] -> [a0-9]

      unless bracket_expr.include?('[:') || bracket_expr.include?('[.') || bracket_expr.include?('[=')
        return bracket_expr
      end

      # Extract content between [ and ]
      content = bracket_expr[1...-1]

      # Check for negation
      negation = ''
      if content.start_with?('!') || content.start_with?('^')
        negation = content[0]
        content = content[1..]
      end

      # Expand all POSIX classes
      expanded_content = content.gsub(/\[:([a-z]+):\]/) do |match|
        class_name = $1
        if POSIX_CHAR_CLASSES.key?(class_name)
          POSIX_CHAR_CLASSES[class_name]
        else
          # Unknown class, keep as-is (will likely fail to match)
          match
        end
      end

      # Collating symbols / equivalence classes -> literal char (unknown -> drop).
      resolve = ->(name) { name.length == 1 ? name : ExecutionContext::COLLATING_SYMBOLS[name] }
      expanded_content = expanded_content.gsub(/\[\.(.*?)\.\]/) { resolve.call($1) || '' }
      expanded_content = expanded_content.gsub(/\[=(.*?)=\]/) { resolve.call($1) || '' }

      "[#{negation}#{expanded_content}]"
    end

    def expand_locale_ranges(pattern)
      # When globasciiranges is disabled, expand letter ranges to include both cases
      # This approximates locale-aware collation where [a-z] might match A-Z too
      # Transform [a-z] to [a-zA-Z], [A-Z] to [A-Za-z], etc.
      result = +''
      i = 0
      while i < pattern.length
        if pattern[i] == '['
          # Find the end of the bracket expression
          j = i + 1
          j += 1 if j < pattern.length && (pattern[j] == '!' || pattern[j] == '^')  # negation
          j += 1 if j < pattern.length && pattern[j] == ']'  # literal ] at start
          while j < pattern.length && pattern[j] != ']'
            j += 1
          end
          if j < pattern.length
            # Extract bracket contents and expand ranges
            bracket_content = pattern[i + 1...j]
            expanded = expand_bracket_ranges(bracket_content)
            result << '[' << expanded << ']'
            i = j + 1
          else
            result << pattern[i]
            i += 1
          end
        else
          result << pattern[i]
          i += 1
        end
      end
      result
    end

    def expand_bracket_ranges(content)
      # Expand letter ranges in bracket expression to include both cases
      # e.g., "a-z" becomes "a-zA-Z", "A-M" becomes "A-Ma-m"
      result = +''
      i = 0

      # Handle negation prefix
      if i < content.length && (content[i] == '!' || content[i] == '^')
        result << content[i]
        i += 1
      end

      while i < content.length
        # Check for a range pattern: char-char
        if i + 2 < content.length && content[i + 1] == '-' && content[i + 2] != ']'
          start_char = content[i]
          end_char = content[i + 2]

          # Check if this is a letter range
          if start_char =~ /[a-zA-Z]/ && end_char =~ /[a-zA-Z]/
            # Add the original range
            result << start_char << '-' << end_char
            # Add the opposite case range if it's a single-case range
            if start_char =~ /[a-z]/ && end_char =~ /[a-z]/
              # Lowercase range - add uppercase equivalent
              result << start_char.upcase << '-' << end_char.upcase
            elsif start_char =~ /[A-Z]/ && end_char =~ /[A-Z]/
              # Uppercase range - add lowercase equivalent
              result << start_char.downcase << '-' << end_char.downcase
            end
            i += 3
          else
            # Not a letter range, keep as-is
            result << content[i]
            i += 1
          end
        else
          result << content[i]
          i += 1
        end
      end

      result
    end

    def has_extglob?(pattern)
      # Check if pattern contains extended glob operators: ?() *() +() @() !()
      pattern.match?(/[?*+@!]\([^)]*\)/)
    end

    def extglob_to_regex(pattern)
      # Convert extended glob pattern to Ruby regex
      result = +''
      i = 0

      while i < pattern.length
        char = pattern[i]

        case char
        when '\\'
          # Escape next character
          result << Regexp.escape(pattern[i + 1] || '')
          i += 2
        when '?'
          if pattern[i + 1] == '('
            # ?(pattern) - zero or one
            end_idx = find_matching_paren(pattern, i + 1)
            inner = pattern[i + 2...end_idx]
            result << "(?:#{extglob_alternatives_to_regex(inner)})?"
            i = end_idx + 1
          else
            # Regular ? glob - match any single character
            result << '.'
            i += 1
          end
        when '*'
          if pattern[i + 1] == '('
            # *(pattern) - zero or more
            end_idx = find_matching_paren(pattern, i + 1)
            inner = pattern[i + 2...end_idx]
            result << "(?:#{extglob_alternatives_to_regex(inner)})*"
            i = end_idx + 1
          else
            # Regular * glob - match any characters
            result << '.*'
            i += 1
          end
        when '+'
          if pattern[i + 1] == '('
            # +(pattern) - one or more
            end_idx = find_matching_paren(pattern, i + 1)
            inner = pattern[i + 2...end_idx]
            result << "(?:#{extglob_alternatives_to_regex(inner)})+"
            i = end_idx + 1
          else
            result << Regexp.escape(char)
            i += 1
          end
        when '@'
          if pattern[i + 1] == '('
            # @(pattern) - exactly one
            end_idx = find_matching_paren(pattern, i + 1)
            inner = pattern[i + 2...end_idx]
            result << "(?:#{extglob_alternatives_to_regex(inner)})"
            i = end_idx + 1
          else
            result << Regexp.escape(char)
            i += 1
          end
        when '!'
          if pattern[i + 1] == '('
            # !(pattern) - anything except
            end_idx = find_matching_paren(pattern, i + 1)
            inner = pattern[i + 2...end_idx]
            # `a!(X)b` must not match aXb: the part that may not match here
            # is the inner pattern followed by whatever the pattern has after
            # the group, up to the end
            rest = extglob_to_regex(pattern[end_idx + 1..]).source.delete_prefix('\A').delete_suffix('\z')
            result << "(?!(?:#{extglob_alternatives_to_regex(inner)})#{rest}\\z).*"
            i = end_idx + 1
          else
            result << Regexp.escape(char)
            i += 1
          end
        when '['
          # Character class - find the closing ]
          end_idx = pattern.index(']', i + 1)
          if end_idx
            result << pattern[i..end_idx]
            i = end_idx + 1
          else
            result << Regexp.escape(char)
            i += 1
          end
        when '.'
          result << '\\.'
          i += 1
        else
          result << Regexp.escape(char)
          i += 1
        end
      end

      Regexp.new("\\A#{result}\\z")
    end

    def extglob_alternatives_to_regex(inner)
      # Convert pipe-separated alternatives to regex alternatives
      # Handle nested patterns
      alternatives = split_extglob_alternatives(inner)
      alternatives.map { |alt| extglob_simple_to_regex(alt) }.join('|')
    end

    def split_extglob_alternatives(inner)
      # Split on | but respect nested parentheses
      result = []
      current = +''
      depth = 0

      inner.each_char do |char|
        case char
        when '('
          depth += 1
          current << char
        when ')'
          depth -= 1
          current << char
        when '|'
          if depth == 0
            result << current
            current = +''
          else
            current << char
          end
        else
          current << char
        end
      end
      result << current unless current.empty?
      result
    end

    def extglob_simple_to_regex(pattern)
      # Convert simple glob pattern (inside extglob parens) to regex
      result = +''
      i = 0

      while i < pattern.length
        char = pattern[i]
        case char
        when '*'
          result << '.*'
        when '?'
          result << '.'
        when '['
          end_idx = pattern.index(']', i + 1)
          if end_idx
            result << pattern[i..end_idx]
            i = end_idx
          else
            result << Regexp.escape(char)
          end
        when '.'
          result << '\\.'
        else
          result << Regexp.escape(char)
        end
        i += 1
      end
      result
    end

    def find_matching_paren(str, start_idx)
      depth = 0
      i = start_idx
      while i < str.length
        case str[i]
        when '('
          depth += 1
        when ')'
          depth -= 1
          return i if depth == 0
        end
        i += 1
      end
      str.length
    end

    # A list `{a,b}` has a comma at its own level; a comma only inside a
    # nested group (`{x{1,2}}`) makes the outer braces literal
    def brace_list?(content)
      depth = 0
      content.each_char do |c|
        case c
        when "{" then depth += 1
        when "}" then depth -= 1
        when "," then return true if depth == 0
        end
      end
      false
    end
    
    def expand_braces(str)
      # Find the first brace group to expand
      # Return array of expanded strings
      return [str] unless str.include?('{')

      # Find matching braces, handling nesting
      start_idx = nil
      depth = 0
      i = 0

      while i < str.length
        case str[i]
        when '\\'
          i += 2  # Skip escaped character
          next
        when '{'
          start_idx = i if depth == 0
          depth += 1
        when '}'
          depth -= 1
          if depth == 0 && start_idx
            # Found a complete brace group
            prefix = str[0...start_idx]
            suffix = str[i + 1..]
            content = str[start_idx + 1...i]

            # Check if it's a sequence {a..b}, {a..b..step} or a list {a,b,c}
            expansions = if content =~ /\A(-?\d+)\.\.(-?\d+)\.\.(-?\d+)\z/
                           expand_numeric_sequence($1, $2, $3.to_i)
                         elsif content =~ /\A(-?\d+)\.\.(-?\d+)\z/
                           expand_numeric_sequence($1, $2)
                         elsif content =~ /\A([a-zA-Z])\.\.([a-zA-Z])\.\.(-?\d+)\z/
                           expand_letter_sequence($1, $2, $3.to_i)
                         elsif content =~ /\A([a-zA-Z])\.\.([a-zA-Z])\z/
                           expand_letter_sequence($1, $2)
                         elsif brace_list?(content)
                           expand_brace_list(content)
                         else
                           # `{a}`: not a brace expansion. Keep it literally and go
                           # on expanding what is around and inside it (`{a}{b,c}`
                           # gives `{a}b {a}c`, `{x{1,2}}` gives `{x1} {x2}`)
                           return expand_braces(content).flat_map do |inner|
                             expand_braces(suffix).map { |rest| "#{prefix}{#{inner}}#{rest}" }
                           end
                         end

            # Combine prefix, expansions, suffix and recursively expand
            results = []
            expansions.each do |exp|
              combined = "#{prefix}#{exp}#{suffix}"
              results.concat(expand_braces(combined))
            end
            return results
          end
        end
        i += 1
      end

      # No complete brace group found
      [str]
    end

    def expand_numeric_sequence(start_str, end_str, step = nil)
      start_val = start_str.to_i
      end_val = end_str.to_i

      # Zero padding: a leading zero on either end pads every number to the
      # longer of the two as written, sign included (`{-05..05..5}` gives
      # -05 000 005, as in bash)
      padded = [start_str, end_str].any? { |str| str.match?(/\A-?0\d/) }
      width = padded ? [start_str.length, end_str.length].max : 0

      # Determine step (use absolute value, direction is determined by start/end)
      step = step&.abs || 1
      step = 1 if step == 0  # Prevent infinite loop

      # Generate sequence
      result = []
      if start_val <= end_val
        n = start_val
        while n <= end_val
          result << n
          n += step
        end
      else
        n = start_val
        while n >= end_val
          result << n
          n -= step
        end
      end

      result.map do |n|
        if width > 0
          format("%0#{width}d", n)
        else
          n.to_s
        end
      end
    end

    def expand_letter_sequence(start_char, end_char, step = nil)
      step = step&.abs || 1
      step = 1 if step == 0  # Prevent infinite loop

      result = []
      if start_char <= end_char
        c = start_char
        while c <= end_char
          result << c
          c = (c.ord + step).chr
        end
      else
        c = start_char
        while c >= end_char
          result << c
          c = (c.ord - step).chr
        end
      end
      result
    end

    def expand_brace_list(content)
      # Split on commas, but respect nested braces
      items = []
      current = +''
      depth = 0

      i = 0
      while i < content.length
        char = content[i]
        if char == '\\'
          # `{a\,b,c}`: an escaped comma or brace is part of the alternative
          current << char << content[i + 1].to_s
          i += 2
          next
        end
        i += 1
        case char
        when '{'
          depth += 1
          current << char
        when '}'
          depth -= 1
          current << char
        when ','
          if depth == 0
            items << current
            current = +''
          else
            current << char
          end
        else
          current << char
        end
      end
      items << current # an empty alternative yields the surrounding text alone

      # Recursively expand any nested braces in items
      items.flat_map { |item| expand_braces(item) }
    end

    # Format time output according to TIMEFORMAT variable
    # Escape sequences:
    #   %% - literal %
    #   %[p][l]R - real (elapsed) time in seconds
    #   %[p][l]U - user CPU time in seconds
    #   %[p][l]S - system CPU time in seconds
    #   %P - CPU percentage ((user + sys) / real * 100)
    # Optional modifiers:
    #   p - precision (0-3 digits after decimal, default 3)
    #   l - long format with minutes (e.g., 1m30.000s)
    def format_timeformat(fmt, real, user, sys)
      result = +''
      i = 0

      while i < fmt.length
        if fmt[i] == '%'
          i += 1
          break if i >= fmt.length

          # Check for %%
          if fmt[i] == '%'
            result << '%'
            i += 1
            next
          end

          # Parse optional precision (0-9)
          precision = 3
          if fmt[i] =~ /[0-9]/
            precision = fmt[i].to_i
            i += 1
          end

          # Parse optional 'l' for long format
          long_format = false
          if i < fmt.length && fmt[i] == 'l'
            long_format = true
            i += 1
          end

          # Parse the time specifier
          break if i >= fmt.length
          case fmt[i]
          when 'R'
            result << format_time_value(real, precision, long_format)
          when 'U'
            result << format_time_value(user, precision, long_format)
          when 'S'
            result << format_time_value(sys, precision, long_format)
          when 'P'
            # CPU percentage
            pct = real > 0 ? ((user + sys) / real * 100) : 0
            result << format("%.#{precision}f", pct)
          else
            # Unknown specifier, keep literal
            result << '%' << fmt[i]
          end
          i += 1
        elsif fmt[i] == '\\'
          # Handle escape sequences
          i += 1
          break if i >= fmt.length
          case fmt[i]
          when 'n'
            result << "\n"
          when 't'
            result << "\t"
          else
            result << fmt[i]
          end
          i += 1
        else
          result << fmt[i]
          i += 1
        end
      end

      result
    end

    def format_time_value(seconds, precision, long_format)
      if long_format
        # Long format: minutes and seconds (e.g., 1m30.000s)
        mins = (seconds / 60).to_i
        secs = seconds % 60
        if precision > 0
          format('%dm%.*fs', mins, precision, secs)
        else
          format('%dm%ds', mins, secs.to_i)
        end
      else
        # Short format: just seconds
        if precision > 0
          format('%.*f', precision, seconds)
        else
          format('%d', seconds.to_i)
        end
      end
    end

    def eval_cond_expr(parts, start_idx, end_idx)
      # Handle empty expression
      return true if start_idx >= end_idx

      tokens = parts[start_idx...end_idx]
      return true if tokens.empty?

      # Handle logical OR (lowest precedence)
      or_idx = find_logical_op(tokens, '||')
      if or_idx
        left = eval_cond_expr(tokens, 0, or_idx)
        return true if left  # Short-circuit
        return eval_cond_expr(tokens, or_idx + 1, tokens.length)
      end

      # Handle logical AND
      and_idx = find_logical_op(tokens, '&&')
      if and_idx
        left = eval_cond_expr(tokens, 0, and_idx)
        return false unless left  # Short-circuit
        return eval_cond_expr(tokens, and_idx + 1, tokens.length)
      end

      # Handle grouping with parentheses
      if tokens.first == '(' && tokens.last == ')'
        return eval_cond_expr(tokens[1...-1], 0, tokens.length - 2)
      end

      # Handle negation
      if tokens.first == '!'
        return !eval_cond_expr(tokens[1..], 0, tokens.length - 1)
      end

      # Evaluate primary expression
      eval_cond_primary(tokens)
    end

    def find_logical_op(tokens, op)
      # Find logical operator at depth 0 (not inside parens)
      depth = 0
      tokens.each_with_index do |token, i|
        case token
        when '('
          depth += 1
        when ')'
          depth -= 1
        when op
          return i if depth == 0
        end
      end
      nil
    end

    def eval_cond_primary(tokens)
      return true if tokens.empty?

      # Unary file tests: -e file, -f file, etc.
      if tokens.length == 2 && tokens[0].start_with?('-')
        return eval_unary_test(tokens[0], tokens[1])
      end

      # Unary string tests
      if tokens.length == 1
        # Non-empty string is true
        return !tokens[0].to_s.empty?
      end

      # Binary operators
      if tokens.length == 3
        left, op, right = tokens
        return eval_binary_test(left, op, right)
      end

      # More complex expressions - try to find binary operator
      if tokens.length > 3
        # Look for binary operators in the middle
        tokens.each_with_index do |token, i|
          next if i == 0 || i == tokens.length - 1
          if %w[== != =~ < > -eq -ne -lt -le -gt -ge -nt -ot -ef].include?(token)
            left = tokens[0...i].join(' ')
            right_parts = tokens[i + 1..]
            # For regex (=~), reconstruct pattern without spaces around parens
            # For glob (== !=), also reconstruct to preserve extglob patterns
            right = if token == '=~'
                      reconstruct_regex_pattern(right_parts)
                    elsif token == '==' || token == '!='
                      reconstruct_glob_pattern(right_parts)
                    else
                      right_parts.join(' ')
                    end
            return eval_binary_test(left, token, right)
          end
        end
      end

      # Default: non-empty is true
      !tokens.join.empty?
    end

    def eval_unary_test(op, arg)
      case op
      when '-z' then arg.to_s.empty?
      when '-n' then !arg.to_s.empty?
      when '-e' then File.exist?(arg)
      when '-f' then File.file?(arg)
      when '-d' then File.directory?(arg)
      when '-r' then File.readable?(arg)
      when '-w' then File.writable?(arg)
      when '-x' then File.executable?(arg)
      when '-s' then File.exist?(arg) && File.size(arg) > 0
      when '-L', '-h' then File.symlink?(arg)
      when '-b' then File.exist?(arg) && File.stat(arg).blockdev?
      when '-c' then File.exist?(arg) && File.stat(arg).chardev?
      when '-p' then File.exist?(arg) && File.stat(arg).pipe?
      when '-S' then File.exist?(arg) && File.stat(arg).socket?
      when '-t' then $stdin.tty? && arg.to_i == 0  # -t fd
      when '-O' then File.exist?(arg) && File.owned?(arg)
      when '-G' then File.exist?(arg) && File.grpowned?(arg)
      when '-N' then File.exist?(arg) && File.mtime(arg) > File.atime(arg)
      when '-v' then ENV.key?(arg) || instance_variable_defined?("@#{arg}") rescue false
      else false
      end
    rescue SystemCallError
      false
    end

    def eval_binary_test(left, op, right)
      case op
      # String comparison
      when '=='
        # Pattern matching: right side is a pattern
        cond_pattern_match?(left, right)
      when '!='
        !cond_pattern_match?(left, right)
      when '=~'
        # Regex matching
        cond_regex_match?(left, right)
      when '<'
        left.to_s < right.to_s
      when '>'
        left.to_s > right.to_s
      # Integer comparison
      when '-eq' then left.to_i == right.to_i
      when '-ne' then left.to_i != right.to_i
      when '-lt' then left.to_i < right.to_i
      when '-le' then left.to_i <= right.to_i
      when '-gt' then left.to_i > right.to_i
      when '-ge' then left.to_i >= right.to_i
      # File comparison
      when '-nt'
        File.exist?(left) && File.exist?(right) && File.mtime(left) > File.mtime(right)
      when '-ot'
        File.exist?(left) && File.exist?(right) && File.mtime(left) < File.mtime(right)
      when '-ef'
        File.exist?(left) && File.exist?(right) &&
          File.stat(left).dev == File.stat(right).dev &&
          File.stat(left).ino == File.stat(right).ino
      else
        false
      end
    rescue SystemCallError, RegexpError
      false
    end

    def cond_pattern_match?(string, pattern)
      # In [[ ]], == does glob pattern matching (not literal)
      # Handle extglob patterns when extglob is enabled
      if Builtins.shopt_enabled?('extglob') && has_extglob?(pattern)
        # Convert extglob pattern to regex for matching
        # extglob_to_regex returns a Regexp with anchors already included
        base_regex = extglob_to_regex(pattern)
        if Builtins.shopt_enabled?('nocasematch')
          # Rebuild regex with case-insensitive flag
          regex = Regexp.new(base_regex.source, Regexp::IGNORECASE)
        else
          regex = base_regex
        end
        !!string.match?(regex)
      else
        # Use File.fnmatch for standard glob patterns
        flags = Builtins.shopt_enabled?('nocasematch') ? File::FNM_CASEFOLD : 0
        File.fnmatch(pattern, string, File::FNM_EXTGLOB | flags)
      end
    end

    def reconstruct_regex_pattern(parts)
      # Reconstruct regex pattern from tokenized parts
      # Parentheses and regex anchors should be directly attached (no spaces)
      result = +''
      regex_special = %w[( ) ^ $ * + ? | [ ] { }]
      parts.each_with_index do |part, i|
        if regex_special.include?(part)
          # Special regex characters don't get spaces around them
          result << part
        else
          # Add space before if previous wasn't a special char and result doesn't end with one
          prev_part = i > 0 ? parts[i - 1] : nil
          needs_space = i > 0 && !result.empty? && !regex_special.include?(prev_part) &&
                        !regex_special.any? { |s| result.end_with?(s) }
          result << ' ' if needs_space
          result << part
        end
      end
      result
    end

    def reconstruct_glob_pattern(parts)
      # Reconstruct glob pattern from tokenized parts
      # For extglob patterns like @(a|b), ?(x), *(y), +(z), !(w),
      # parentheses and pipe should be directly attached (no spaces)
      result = +''
      glob_special = %w[( ) |]
      parts.each_with_index do |part, i|
        if glob_special.include?(part)
          # Special glob characters don't get spaces around them
          result << part
        else
          # Add space before if previous wasn't a special char and result doesn't end with one
          prev_part = i > 0 ? parts[i - 1] : nil
          needs_space = i > 0 && !result.empty? && !glob_special.include?(prev_part) &&
                        !glob_special.any? { |s| result.end_with?(s) }
          result << ' ' if needs_space
          result << part
        end
      end
      result
    end

    def cond_regex_match?(string, pattern)
      # =~ does regex matching, sets RUBISH_REMATCH
      flags = Builtins.shopt_enabled?('nocasematch') ? Regexp::IGNORECASE : 0
      regex = Regexp.new(pattern, flags)
      match = regex.match(string)
      if match
        # Set RUBISH_REMATCH array
        Builtins.set_array('RUBISH_REMATCH', match.to_a)
        true
      else
        Builtins.set_array('RUBISH_REMATCH', [])
        false
      end
    rescue RegexpError
      false
    end

    def expand_heredoc_content(content)
      # Expand variables in heredoc content. Heredocs follow DQ backslash
      # rules — `\X` for any X not in $/`/"/\/newline is preserved.
      expand_string_content(content, quoted: true, heredoc: true)
    end

    # PWD from the environment is kept when it names the working directory
    # (so a path through a symlink stays), and replaced by the real one
    # otherwise (bash)
    def correct_inherited_pwd
      cwd = Dir.pwd
      inherited = ENV['PWD']
      return if inherited && !inherited.empty? && File.directory?(inherited) && File.realpath(inherited) == File.realpath(cwd)

      ENV['PWD'] = cwd
    rescue SystemCallError
      nil
    end

    # Every heredoc node in the tree, in source order (the order the
    # bodies follow their lines in the input)
    def find_heredocs(ast, found = [])
      case ast
      when AST::Heredoc
        # `cat <<A <<B` nests B around A: the inner node is the earlier operator
        find_heredocs(ast.command, found)
        found << ast
      when Array
        ast.each { |node| find_heredocs(node, found) }
      when Data
        ast.to_h.each_value { |value| find_heredocs(value, found) }
      end
      found
    end

    # A heredoc operator and its delimiter word (which may be quoted in
    # part: `'EOF'`, `EO"F"`, `\EOF`); not a herestring
    HEREDOC_OPERATOR = /(?<![<>])<<(?!<)(-?)\s*((?:[^\s;|&<>()'"\\]|'[^']*'|"[^"]*"|\\.)+)/

    # The delimiter a heredoc operator's word stands for, quotes removed
    def self.heredoc_delimiter(word)
      word.gsub(/'([^']*)'|"([^"]*)"|\\(.)/) { $1 || $2 || $3 }
    end

    # Split input that carries heredoc bodies into the text to lex and the
    # bodies, in order: each line's operators are followed by their bodies
    def extract_heredocs_from_string(input)
      lines = input.split("\n", -1)
      lex_lines = []
      contents = []
      i = 0
      while i < lines.length
        line = lines[i]
        i += 1
        lex_lines << line
        line.scan(HEREDOC_OPERATOR).each do |dash, word|
          delimiter = REPL.heredoc_delimiter(word)
          strip_tabs = dash == '-'
          body = []
          while i < lines.length
            candidate = lines[i]
            i += 1
            check = strip_tabs ? candidate.sub(/\A\t+/, '') : candidate
            break if check == delimiter

            body << candidate
          end
          contents << (body.empty? ? '' : body.join("\n") + "\n")
        end
      end
      [lex_lines.join("\n"), contents]
    end

    def collect_heredoc_content(delimiter, strip_tabs)
      lines = []
      loop do
        # A non-interactive shell on a non-tty stdin has no line to offer
        line = continuation_available? ? @frontend.read_simple_line('> ') : nil
        unless line
          $stderr.puts "rubish: warning: here-document delimited by end-of-file (wanted `#{delimiter}')"
          break
        end

        # Check for delimiter (possibly with leading tabs if strip_tabs)
        check_line = strip_tabs ? line.sub(/\A\t+/, '') : line
        if check_line.chomp == delimiter
          break
        end

        lines << line
      end
      lines.join("\n") + (lines.empty? ? '' : "\n")
    end

    def run_err_trap_if_failed
      Builtins.err_trap(@last_status) if @last_status != 0
    end
  end
end
