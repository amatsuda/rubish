# frozen_string_literal: true

require_relative 'test_helper'
require 'pty'
require 'timeout'
require 'tmpdir'

# An interactive shell does not leave stopped jobs behind without a word: the
# first `exit` or Ctrl-D only warns, and a second one in a row exits, as in
# bash. Running jobs are checked too when checkjobs is on.
class TestExitWithStoppedJobs < Test::Unit::TestCase
  EXE = File.expand_path('../exe/rubish', __dir__)
  LIB = File.expand_path('../lib', __dir__)
  CTRL_D = "\x04"
  CTRL_Z = "\x1a"

  # Types the inputs into an interactive shell. Answers what it printed and
  # how many of the inputs it took before it exited (nil if it never did).
  def type(*inputs)
    output = +''
    exited_after = nil
    Dir.mktmpdir('rubish_pty') do |home|
      env = {'HOME' => home, 'TERM' => 'xterm', 'LANG' => 'en_US.UTF-8', 'IGNOREEOF' => nil}
      PTY.spawn(env, RbConfig.ruby, '-I', LIB, EXE, '--norc') do |reader, writer, pid|
        drainer = Thread.new { loop { output << reader.readpartial(4096) } rescue nil }
        begin
          sleep 1
          inputs.each.with_index(1) do |input, i|
            writer.write(input)
            sleep 0.8
            if Process.wait(pid, Process::WNOHANG)
              exited_after = i
              break
            end
          end
        ensure
          # The stopped sleeps get a SIGHUP from the kernel with the shell gone
          Process.kill('KILL', pid) rescue nil
          Process.wait(pid) rescue nil
          drainer.join(1)
          drainer.kill
        end
      end
    end
    [output, exited_after]
  end

  def test_ctrl_d_warns_about_a_stopped_job_and_the_second_one_exits
    output, exited_after = type("sleep 42.1\r", CTRL_Z, CTRL_D, CTRL_D)
    assert_match(/there are 1 stopped jobs/, output)
    assert_equal 4, exited_after
  end

  def test_exit_warns_about_a_stopped_job_and_the_second_one_exits
    output, exited_after = type("sleep 42.2\r", CTRL_Z, "exit\r", "exit\r")
    assert_match(/there are 1 stopped jobs/, output)
    assert_equal 4, exited_after
  end

  def test_a_command_in_between_makes_ctrl_d_warn_again
    output, exited_after = type("sleep 42.3\r", CTRL_Z, CTRL_D, "true\r", CTRL_D)
    assert_equal 2, output.scan(/there are 1 stopped jobs/).size
    assert_nil exited_after
  end

  def test_exit_in_a_subshell_is_not_held_back
    output, = type("sleep 42.4\r", CTRL_Z, "(exit 3); echo \"st=$?\"; x=$(exit 4); echo \"st=$?\"\r")
    assert_match(/st=3/, output)
    assert_match(/st=4/, output)
    assert_no_match(/there are/, output)
  end

  def test_ctrl_d_exits_at_once_with_only_a_running_job
    _, exited_after = type("sleep 5.1 &\r", CTRL_D)
    assert_equal 2, exited_after
  end

  def test_ctrl_d_warns_about_a_running_job_with_checkjobs
    output, exited_after = type("shopt -s checkjobs; sleep 5.2 &\r", CTRL_D, CTRL_D)
    assert_match(/there are 1 running jobs/, output)
    assert_equal 3, exited_after
  end
end
