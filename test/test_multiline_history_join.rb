# frozen_string_literal: true

require_relative 'test_helper'

# With cmdhist, a command typed over several lines is one history entry,
# joined so that it can run again
class TestMultilineHistoryJoin < Test::Unit::TestCase
  include TestHelper

  def setup
    @repl = Rubish::REPL.new
    @saved = Reline::HISTORY.to_a
    Reline::HISTORY.clear
  end

  def teardown
    Reline::HISTORY.clear
    @saved.each { |line| Reline::HISTORY << line }
  end

  def entry(*lines)
    Reline::HISTORY << lines.first
    @repl.send(:update_multiline_history, lines)
    assert_equal :ok, @repl.try_parse(Reline::HISTORY[-1]), Reline::HISTORY[-1]
    Reline::HISTORY[-1]
  end

  def test_function
    assert_equal 'f() { echo a; }', entry('f() {', 'echo a', '}')
    assert_equal 'function f { echo a; }', entry('function f {', 'echo a', '}')
  end

  def test_brace_group
    assert_equal '{ echo a; echo b; }', entry('{', 'echo a', 'echo b', '}')
  end

  def test_operators
    assert_equal 'echo a && echo b', entry('echo a &&', 'echo b')
    assert_equal 'false || echo b', entry('false ||', 'echo b')
  end

  def test_empty_lines
    assert_equal 'for i in 1; do; echo $i; done', entry('for i in 1; do', '', 'echo $i', 'done')
  end

  def test_brace_as_an_argument
    assert_equal 'for i in 1; do; echo {; done', entry('for i in 1; do', 'echo {', 'done')
  end
end
