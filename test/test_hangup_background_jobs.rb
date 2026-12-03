# frozen_string_literal: true

require_relative 'test_helper'
require 'pty'
require 'timeout'
require 'tmpdir'

# Before an interactive shell dies of SIGHUP it passes the signal on to its
# background jobs, as bash does; a job marked with `disown -h`, or removed
# with `disown`, keeps running
class TestHangupBackgroundJobs < Test::Unit::TestCase
  EXE = File.expand_path('../exe/rubish', __dir__)
  LIB = File.expand_path('../lib', __dir__)

  # The sleeps of one test, found by their unusual duration
  def sleeps(duration)
    IO.popen(['pgrep', '-f', "^sleep #{duration}$"], &:read).split.map(&:to_i)
  end

  # Runs the input lines in an interactive shell, hangs the shell up, and
  # answers whether the job's sleep is still running afterwards
  def survives_hangup?(duration, *lines)
    survived = nil
    Dir.mktmpdir('rubish_pty') do |home|
      env = {'HOME' => home, 'TERM' => 'xterm', 'LANG' => 'en_US.UTF-8'}
      PTY.spawn(env, RbConfig.ruby, '-I', LIB, EXE, '--norc') do |reader, writer, pid|
        # A process cannot finish exiting on macOS while its output to the
        # pty is unread
        drainer = Thread.new { loop { reader.readpartial(4096) } rescue nil }
        begin
          sleep 1
          lines.each do |line|
            writer.write(line)
            sleep 0.8
          end
          Timeout.timeout(10) { sleep 0.1 while sleeps(duration).empty? }
          Process.kill('HUP', pid)
          Process.wait(pid)
          deadline = Time.now + 3
          sleep 0.1 while !sleeps(duration).empty? && Time.now < deadline
          survived = !sleeps(duration).empty?
        ensure
          sleeps(duration).each { |job| Process.kill('KILL', job) rescue nil }
          Process.kill('KILL', pid) rescue nil
          drainer.kill
          Process.wait(pid) rescue nil
        end
      end
    end
    survived
  end

  def test_hangup_ends_a_background_job
    assert_false survives_hangup?(41.1, "sleep 41.1 &\r")
  end

  def test_hangup_ends_a_job_resumed_in_the_background
    assert_false survives_hangup?(41.2, "sleep 41.2\r", "\x1a", "bg\r")
  end

  def test_a_job_marked_with_disown_h_survives_the_hangup
    assert_true survives_hangup?(41.3, "sleep 41.3 & disown -h\r")
  end

  def test_a_disowned_job_survives_the_hangup
    assert_true survives_hangup?(41.4, "sleep 41.4 & disown\r")
  end
end
