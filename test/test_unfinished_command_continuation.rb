# frozen_string_literal: true

require_relative 'test_helper'

# A command whose closing word has not been typed yet asks for more lines,
# whatever kind of command it is
class TestUnfinishedCommandContinuation < Test::Unit::TestCase
  include TestHelper

  class Lines < Rubish::Frontend::Base
    attr_reader :rest

    def initialize(lines)
      @rest = lines
    end

    def read_line(prompt:, rprompt: nil)
      @rest.shift
    end
  end

  def run_lines(first, *rest)
    frontend = Lines.new(rest)
    @repl = Rubish::REPL.new(frontend: frontend)
    out = capture_output { @repl.send(:execute, first) }
    assert_empty frontend.rest, 'every line belongs to the command'
    out
  end

  def test_for_loop
    assert_equal "n1\nn2\n", run_lines('for i in 1 2; do', 'echo n$i', 'done')
  end

  def test_for_loop_with_do_on_its_own_line
    assert_equal "n1\nn2\n", run_lines('for i in 1 2', 'do', 'echo n$i', 'done')
  end

  def test_arithmetic_for_loop
    assert_equal "0\n1\n", run_lines('for ((i=0; i<2; i++)); do', 'echo $i', 'done')
  end

  def test_loop_with_a_brace_body
    assert_equal "1\n2\n", run_lines('for i in 1 2; {', 'echo $i', '}')
  end

  def test_nested_loops
    assert_equal "1a\n1b\n", run_lines('for i in 1; do', 'for j in a b; do', 'echo $i$j', 'done', 'done')
  end

  def test_brace_group
    assert_equal "a\nb\n", run_lines('{', 'echo a', 'echo b', '}')
  end

  def test_function
    assert_equal "in f\n", run_lines('f() {', 'echo in f', '}; f')
  end

  def test_if_else
    assert_equal "b\n", run_lines('if false', 'then', 'echo a', 'else', 'echo b', 'fi')
  end

  def test_case
    assert_equal "yes\n", run_lines('case x in', 'y) echo no;;', 'x)', 'echo yes', ';;', 'esac')
  end

  def test_subshell
    run_lines('(', 'cd /', 'exit 3', ')')
    assert_equal 3, @repl.instance_variable_get(:@last_status)
  end

  def test_empty_and_comment_lines
    assert_equal "1\n", run_lines('for i in 1; do', '', '# a comment', 'echo $i # another', 'done')
  end

  def test_command_after_an_operator
    assert_equal "a\nb\n", run_lines('echo a &&', 'echo b')
  end

  def test_try_parse_tells_unfinished_from_wrong
    repl = Rubish::REPL.new(frontend: Lines.new([]))
    ['for i in 1 2; do', '{ echo a', 'for i in 1; {'].each { |line| assert_equal :incomplete, repl.try_parse(line), line }
    ['fi', '}', 'echo )'].each { |line| assert_equal :error, repl.try_parse(line), line }
  end
end
