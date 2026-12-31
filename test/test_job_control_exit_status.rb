# frozen_string_literal: true

require_relative 'test_helper'
require 'pty'
require 'timeout'
require 'tmpdir'

# $? after a job left the foreground, as bash has it
class TestJobControlExitStatus < Test::Unit::TestCase
  EXE = File.expand_path('../exe/rubish', __dir__)
  LIB = File.expand_path('../lib', __dir__)
  STOPPED = 128 + Signal.list['TSTP']

  def interactive_shell
    Dir.mktmpdir('rubish_pty') do |home|
      env = {'HOME' => home, 'TERM' => 'xterm', 'LANG' => 'en_US.UTF-8'}
      PTY.spawn(env, RbConfig.ruby, '-I', LIB, EXE, '--norc') do |reader, writer, pid|
        begin
          @reader = reader
          @writer = writer
          read_until(/\$ /)
          yield
        ensure
          Process.kill('KILL', pid) rescue nil
          Timeout.timeout(5) { loop { reader.readpartial(4096) } } rescue nil
          Process.wait(pid) rescue nil
        end
      end
    end
  end

  def read_until(pattern, timeout: 10)
    buffer = +''
    Timeout.timeout(timeout) do
      buffer << @reader.readpartial(4096) until buffer.gsub(/\e\[[0-9;?]*[A-Za-z]/, '').match?(pattern)
    end
    buffer.gsub(/\e\[[0-9;?]*[A-Za-z]/, '')
  rescue Timeout::Error
    flunk "timed out waiting for #{pattern.inspect}; got: #{buffer.gsub(/\e\[[0-9;?]*[A-Za-z]/, '')[-300..] || buffer}"
  end

  # The job says when it runs, so that a key is not sent before it has the terminal
  def start(command)
    @writer.write("#{command}\r")
    read_until(/started\r?\n/)
    sleep 0.2
  end

  def last_status
    @writer.write("echo status=$?.\r")
    read_until(/status=\d+\./)[/status=(\d+)\./, 1].to_i
  end

  JOB = "sh -c 'echo started; sleep 30; exit 0'"

  def stop_job
    start(JOB)
    @writer.write("\x1a")
    read_until(/Stopped/)
  end

  def resume_job
    @writer.write("fg\r")
    read_until(/sh -c .*exit 0/)
    sleep 0.5
  end

  def test_command_stopped_in_the_foreground
    interactive_shell do
      stop_job
      assert_equal STOPPED, last_status
    end
  end

  def test_fg_of_a_job_that_is_interrupted
    interactive_shell do
      stop_job
      resume_job
      @writer.write("\x03")
      assert_equal 128 + Signal.list['INT'], last_status
    end
  end

  def test_fg_of_a_job_that_is_stopped_again
    interactive_shell do
      stop_job
      resume_job
      @writer.write("\x1a")
      read_until(/Stopped/)
      assert_equal STOPPED, last_status
    end
  end

  def test_fg_of_a_job_that_exits
    interactive_shell do
      @writer.write("sh -c 'sleep 1; exit 7' &\r")
      read_until(/\[1\] \d+/)
      @writer.write("fg\r")
      sleep 1.5
      assert_equal 7, last_status
    end
  end

  def test_fg_of_a_job_that_succeeds
    interactive_shell do
      @writer.write("sleep 1 &\r")
      read_until(/\[1\] \d+/)
      @writer.write("fg\r")
      sleep 1.5
      assert_equal 0, last_status
    end
  end
end
