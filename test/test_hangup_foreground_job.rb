# frozen_string_literal: true

require_relative 'test_helper'
require 'pty'
require 'timeout'
require 'tmpdir'

# A SIGHUP that ends an interactive shell must also end the job the shell
# is waiting for; otherwise the job keeps running with no terminal
class TestHangupForegroundJob < Test::Unit::TestCase
  EXE = File.expand_path('../exe/rubish', __dir__)
  LIB = File.expand_path('../lib', __dir__)

  def interactive_shell
    Dir.mktmpdir('rubish_pty') do |home|
      env = {'HOME' => home, 'TERM' => 'xterm', 'LANG' => 'en_US.UTF-8'}
      PTY.spawn(env, RbConfig.ruby, '-I', LIB, EXE, '--norc') do |reader, writer, pid|
        begin
          yield reader, writer, pid
        ensure
          Process.kill('KILL', pid) rescue nil
          # macOS does not let the session leader finish exiting until the pty
          # master has been drained, so read to EOF before reaping
          Timeout.timeout(5) { loop { reader.readpartial(4096) } } rescue nil
          Process.wait(pid) rescue nil
        end
      end
    end
  end

  def read_until(reader, pattern, timeout: 10)
    buffer = +''
    Timeout.timeout(timeout) do
      buffer << reader.readpartial(4096) until buffer.match?(pattern)
    end
    buffer
  rescue Timeout::Error
    flunk "timed out waiting for #{pattern.inspect}; got: #{buffer.gsub(/\e\[[0-9;?]*[A-Za-z]/, '')[-300..] || buffer}"
  end

  def children_of(pid)
    IO.popen(['pgrep', '-P', pid.to_s], &:read).split.map(&:to_i)
  end

  def running?(pid)
    state = IO.popen(['ps', '-o', 'stat=', '-p', pid.to_s], &:read).strip
    !state.empty? && !state.start_with?('Z')
  end

  # Returns once the shell has handed the terminal to a job
  def wait_for_foreground_job(pid)
    Timeout.timeout(10) do
      loop do
        foreground_pgid, shell_pgid = IO.popen(['ps', '-o', 'tpgid=,pgid=', '-p', pid.to_s], &:read).split
        break if foreground_pgid != shell_pgid
        sleep 0.1
      end
    end
  rescue Timeout::Error
    flunk 'timed out waiting for a job to take the terminal'
  end

  # Runs the commands, hangs up the shell while it waits for the last one,
  # and returns the job's processes that are still running afterwards
  def survivors_of_hangup(*commands)
    survivors = nil
    interactive_shell do |reader, writer, pid|
      read_until(reader, /\$ /)
      commands.each do |command|
        writer.write("#{command}\r")
        sleep 0.5
      end
      wait_for_foreground_job(pid)
      jobs = children_of(pid)
      assert_not_empty jobs, 'the job must be running before the hangup'

      # A process cannot finish exiting on macOS while its output to the pty
      # is unread, so keep reading while the job is hung up
      drainer = Thread.new { loop { reader.readpartial(4096) } rescue nil }
      Process.kill('HUP', pid)
      begin
        Timeout.timeout(5) { sleep 0.1 while jobs.any? { |job| running?(job) } }
      rescue Timeout::Error
        # Reported through the return value
      end
      survivors = jobs.select { |job| running?(job) }
    ensure
      drainer&.kill
      jobs&.each { |job| Process.kill('KILL', job) rescue nil }
    end
    survivors
  end

  def test_hangup_reaches_a_foreground_command
    assert_empty survivors_of_hangup('sleep 30')
  end

  def test_hangup_reaches_a_foreground_pipeline
    assert_empty survivors_of_hangup('sleep 30 | cat')
  end

  def test_hangup_reaches_a_job_brought_to_the_foreground
    assert_empty survivors_of_hangup('sleep 30 &', 'fg')
  end
end
