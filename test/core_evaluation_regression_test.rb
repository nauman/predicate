# frozen_string_literal: true

require_relative 'test_helper'

# Regressions for nauman/predicate#4 that 1.3.0 fixes without changing the
# public contract (raw predicate return values are still passed through).
class CoreEvaluationRegressionTest < Minitest::Test
  def test_nested_thread_safe_calls_do_not_deadlock
    core = Predicate::Core.new(:example, thread_safe: true)
    core.add_predicate(:inner) { true }
    core.add_predicate(:outer) { |state| core.call(:inner, state) }
    assert_equal true, core.call(:outer, {})
  end

  def test_nested_thread_safe_section_calls_do_not_deadlock
    core = Predicate::Core.new(:example, thread_safe: true)
    core.add_predicate(:inner) { true }
    core.add_section(:group) { |p| p[:outer] = ->(s) { core.call(:inner, s) } }
    assert_equal true, core.call_section(:group, :outer, {})
  end

  def test_exception_is_not_cached
    core = Predicate::Core.new(:example)
    attempts = 0
    core.add_predicate(:retryable) do
      attempts += 1
      raise 'temporary' if attempts == 1

      true
    end
    assert_equal false, core.call(:retryable, {})
    assert_equal true, core.call(:retryable, {})
  end

  def test_section_exception_is_not_cached
    core = Predicate::Core.new(:example)
    attempts = 0
    core.add_section(:group) do |p|
      p[:retryable] = lambda do |_|
        attempts += 1
        raise 'temporary' if attempts == 1

        true
      end
    end
    assert_equal false, core.call_section(:group, :retryable, {})
    assert_equal true, core.call_section(:group, :retryable, {})
  end

  def test_section_replacement_invalidates_cache
    core = Predicate::Core.new(:example)
    core.add_section(:group) { |p| p[:ready] = ->(_) { true } }
    assert_equal true, core.call_section(:group, :ready, {})
    assert_equal true, core.call(:ready, {})
    core.add_section(:group) { |p| p[:ready] = ->(_) { false } }
    assert_equal false, core.call_section(:group, :ready, {})
    assert_equal false, core.call(:ready, {})
  end

  def test_direct_and_section_cache_names_do_not_collide
    core = Predicate::Core.new(:example)
    core.add_predicate(:group_ready) { true }
    core.add_section(:group) { |p| p[:ready] = ->(_) { false } }
    assert_equal true, core.call(:group_ready, {})
    assert_equal false, core.call_section(:group, :ready, {})
  end

  def test_raw_values_still_pass_through
    core = Predicate::Core.new(:example)
    core.add_predicate(:value) { |s| s[:value] }
    assert_equal 42, core.call(:value, { value: 42 })
  end

  def test_transient_failure_retries_all_enclosing_predicates
    attempts = 0
    outer_calls = 0
    core = Predicate.define(:retry) do
      blocked do
        attempts += 1
        raise 'temporary' if attempts == 1
        true
      end
      eligible { |s| not_predicate(:blocked).call(s) }
      section(:checks) do
        allowed do |s|
          outer_calls += 1
          eligible(s)
        end
      end
    end

    assert core.call_section(:checks, :allowed, {})
    assert core.call(:blocked, {})
    refute core.call_section(:checks, :allowed, {})
    refute core.call_section(:checks, :allowed, {})
    assert_equal 2, attempts
    assert_equal 2, outer_calls
  end

  def test_combinator_proc_failure_is_retried
    attempts = 0
    core = Predicate.define(:retry) do
      blocked do |state|
        none_of(lambda do |_|
          attempts += 1
          raise 'temporary' if attempts == 1
          true
        end).call(state)
      end
    end

    assert core.call(:blocked, {})
    refute core.call(:blocked, {})
    refute core.call(:blocked, {})
    assert_equal 2, attempts
  end

  def test_a_section_failure_on_another_core_retries_the_parent
    attempts = 0
    dependency = Predicate.define(:dependency) do
      section(:checks) do
        allowed do
          attempts += 1
          raise 'temporary' if attempts == 1
          true
        end
      end
    end
    parent = Predicate.define(:parent) { eligible { |s| dependency.call_section(:checks, :allowed, s) } }

    refute parent.call(:eligible, {})
    assert parent.call(:eligible, {})
    assert_equal 2, attempts
  end

  def test_a_failure_in_another_fiber_does_not_disable_caching
    calls = 0
    core = Predicate.define(:isolation) do
      broken { raise 'temporary' }
      paused do
        calls += 1
        Fiber.yield
        true
      end
    end

    evaluation = Fiber.new { core.call(:paused, {}) }
    evaluation.resume
    refute core.call(:broken, {})
    assert evaluation.resume
    assert_equal 1, core.cache_stats[:cached_results]
    assert core.call(:paused, {})
    assert_equal 1, calls
  end
end
