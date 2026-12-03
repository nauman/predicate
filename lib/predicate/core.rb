# frozen_string_literal: true

require 'digest/sha2'

module Predicate
  # Thread#[] is fiber-local. Every enclosing evaluation can detect a rescued
  # dependency failure, including a dependency evaluated on a different core.
  module EvaluationCache
    def self.revision
      Thread.current[:predicate_cache_revision].to_i
    end

    def self.skip_enclosing_writes
      Thread.current[:predicate_cache_revision] = revision + 1
    end
  end
  private_constant :EvaluationCache

  # Core Engine
  #
  # The central engine for managing and executing predicates.
  #
  # Features::
  # * Predicate registration and execution
  # * State management
  # * Caching with SHA256 keys
  # * Performance monitoring
  # * Section-based organization
  # * Validation helpers (via Validation module)
  #
  # Usage::
  #   core = Predicate::Core.new(:user)
  #   core.add_predicate(:active) { |s| s[:active] == true }
  #   core.call(:active, { active: true })
  #
  # @author Nauman Tariq
  # @version 1.0.0
  class Core
    include Predicate::Validation

    attr_reader :entity, :predicates, :sections

    # Initialize a new predicate core
    # @param entity [Symbol, String] The entity name
    # @param cache_ttl [Numeric, nil] Cache time-to-live in seconds (nil = no expiration)
    # @param thread_safe [Boolean] Enable thread-safe cache operations (default: false)
    # @param strict [Boolean] Raise Predicate::EvaluationError instead of returning
    #   false when a predicate raises or is undefined (default: false)
    def initialize(entity, cache_ttl: nil, thread_safe: false, strict: false)
      @strict = strict
      @entity = entity.to_sym
      @predicates = {}
      @sections = {}
      @memoized_results = {}  # Cache for predicate results
      @cache_timestamps = {}  # Track cache entry creation times (for TTL)
      @cache_ttl = cache_ttl  # nil = no expiration, number = seconds
      @performance_stats = {} # Track performance metrics
      @cache_hits = 0
      @cache_misses = 0
      @cache_size_limit = 1000 # Prevent memory bloat
      @cache_writes = 0        # Track writes for periodic cleanup
      @thread_safe = thread_safe # Enable thread-safe operations
      @cache_mutex = thread_safe ? Mutex.new : nil # Mutex for thread-safety
    end

    # @return [Boolean] True when failures raise instead of reading as false
    def strict?
      @strict
    end

    # Add a predicate to the core
    # @param name [Symbol, String] The predicate name
    # @param block [Proc] The predicate logic
    # @example
    #   core.add_predicate(:has_media) { |s| is_present?(s[:media_attachment_ids]) }
    def add_predicate(name, &block)
      raise InvalidPredicate, 'Predicate block is required' unless block_given?

      synchronize_cache do
        @predicates[name.to_sym] = block
        clear_cache! # Clear cache when predicates change
      end
    end

    # Add section predicates for grouping related predicates
    # @param section_name [Symbol, String] The section name
    # @param block [Proc] Block containing section predicates
    # @example
    #   core.add_section(:media) do |predicates|
    #     predicates[:has_media] = ->(s) { is_present?(s[:media_attachment_ids]) }
    #     predicates[:has_minimum_images] = ->(s) { s[:media_attachment_ids].length >= 1 }
    #   end
    def add_section(section_name, &block)
      raise InvalidPredicate, 'Section block is required' unless block_given?

      synchronize_cache do
        @sections[section_name.to_sym] = block
        clear_cache! # Replacing a section must not serve its old results
      end
    end

    # Call a predicate with state
    # @param name [Symbol, String] The predicate name
    # @param state [Hash] The state to evaluate against
    # @return [Boolean] The predicate result
    # @example
    #   result = core.call(:has_media, { media_attachment_ids: [1, 2] })
    def call(name, state)
      # Wrap entire operation in mutex if thread-safe mode enabled
      synchronize_cache { call_impl(name, state) }
    end

    # Internal implementation of call (extracted for mutex wrapping)
    # @param name [Symbol, String] The predicate name
    # @param state [Hash] The state to evaluate against
    # @return [Boolean] The predicate result
    def call_impl(name, state)
      start_time = Predicate::Util.now

      # Create optimized cache key from predicate name + state hash
      cache_key = create_cache_key(name.to_sym, state)

      # Return cached result if available AND still valid (TTL check)
      if @memoized_results.key?(cache_key) && cache_valid?(cache_key)
        @cache_hits += 1
        track_performance(name, 0.0)
        Predicate::Performance.track_cache_hit(name) if defined?(Predicate::Performance)
        return @memoized_results[cache_key]
      end

      @cache_misses += 1
      Predicate::Performance.track_cache_miss(name) if defined?(Predicate::Performance)

      # Find and execute predicate
      predicate = find_predicate(name)
      unless predicate
        EvaluationCache.skip_enclosing_writes
        raise UndefinedPredicate.new("Undefined predicate: #{name}", predicate_name: name) if @strict

        return false
      end

      begin
        result = evaluate_and_cache(predicate, state, cache_key)

        track_performance(name, Predicate::Util.now - start_time)
        result
      rescue StandardError => e
        EvaluationCache.skip_enclosing_writes
        track_performance(name, Predicate::Util.now - start_time)
        raise evaluation_error(name, e) if @strict

        # Log error but don't raise - predicates should be resilient
        Rails.logger.error "Predicate #{name} failed: #{e.message}" if defined?(Rails) && Rails.respond_to?(:logger)
        false
      end
    end

    # Call a section predicate
    # @param section_name [Symbol, String] The section name
    # @param predicate_name [Symbol, String] The predicate name within the section
    # @param state [Hash] The state to evaluate against
    # @return [Boolean] The predicate result
    # @example
    #   result = core.call_section(:media, :has_media, { media_attachment_ids: [1, 2] })
    def call_section(section_name, predicate_name, state)
      # Wrap entire operation in mutex if thread-safe mode enabled
      synchronize_cache { call_section_impl(section_name, predicate_name, state) }
    end

    # Internal implementation of call_section (extracted for mutex wrapping)
    # @param section_name [Symbol, String] The section name
    # @param predicate_name [Symbol, String] The predicate name within the section
    # @param state [Hash] The state to evaluate against
    # @return [Boolean] The predicate result
    def call_section_impl(section_name, predicate_name, state)
      start_time = Predicate::Util.now

      # Use deterministic cache key (same as regular predicates)
      combined_name = "#{section_name}_#{predicate_name}"
      # Namespaced so section :a/:b_c never shares an entry with direct :a_b_c
      cache_key = create_cache_key([section_name.to_sym, predicate_name.to_sym], state)

      # Check cache with hit/miss tracking (same as regular predicates)
      # Also check TTL validity
      if @memoized_results.key?(cache_key) && cache_valid?(cache_key)
        @cache_hits += 1  # Track cache hit
        track_performance(combined_name.to_sym, 0.0)
        return @memoized_results[cache_key]
      end

      @cache_misses += 1  # Track cache miss

      # Execute section block to get predicates
      section_predicates = {}
      section = @sections[section_name.to_sym]
      section&.call(section_predicates)

      predicate = section_predicates[predicate_name.to_sym]
      unless predicate
        EvaluationCache.skip_enclosing_writes
        if @strict
          raise UndefinedPredicate.new("Undefined section predicate: #{section_name}/#{predicate_name}",
                                       predicate_name: combined_name)
        end

        return false
      end

      begin
        result = evaluate_and_cache(predicate, state, cache_key)

        duration = Predicate::Util.now - start_time
        track_performance(combined_name.to_sym, duration)
        result
      rescue StandardError => e
        EvaluationCache.skip_enclosing_writes
        duration = Predicate::Util.now - start_time
        track_performance(combined_name.to_sym, duration)
        raise evaluation_error(combined_name, e) if @strict

        # Log error but don't raise - predicates should be resilient
        if defined?(Rails) && Rails.respond_to?(:logger)
          Rails.logger.error "Section predicate #{combined_name} failed: #{e.message}"
        end
        false
      end
    end

    # Check if a predicate exists
    # @param name [Symbol, String] The predicate name
    # @return [Boolean] True if predicate exists
    def predicate?(name)
      return @predicates.key?(name.to_sym) unless strict?

      synchronize_cache { !find_predicate(name).nil? }
    end

    # Check if a section exists
    # @param name [Symbol, String] The section name
    # @return [Boolean] True if section exists
    def has_section?(name)
      @sections.key?(name.to_sym)
    end

    # Get all predicate names
    # @return [Array<Symbol>] Array of predicate names
    def predicate_names
      return @predicates.keys unless strict?

      synchronize_cache do
        names = @predicates.keys
        @sections.each_value { |section| names.concat({}.tap(&section).keys) }
        names.uniq
      end
    end

    # Get all section names
    # @return [Array<Symbol>] Array of section names
    def section_names
      @sections.keys
    end

    # Clear the cache
    def clear_cache!
      synchronize_cache do
        @memoized_results.clear
        @cache_timestamps.clear if @cache_ttl
      end
    end

    # Get cache statistics
    # @return [Hash] Cache statistics
    def cache_stats
      {
        cached_results: @memoized_results.size,
        predicates: @predicates.size,
        sections: @sections.size,
        cache_hits: @cache_hits,
        cache_misses: @cache_misses,
        cache_hit_ratio: calculate_cache_hit_ratio
      }
    end

    # Get performance statistics
    # @return [Hash] Performance statistics
    def performance_stats
      @performance_stats.dup
    end

    private

    # Strict mode: wrap a predicate's error, keeping the original as +cause+.
    # An EvaluationError from a nested predicate is passed through unchanged so
    # it still names the predicate that actually failed.
    def evaluation_error(name, error)
      return error if error.is_a?(EvaluationError)

      EvaluationError.new("Predicate #{name} failed: #{error.message}", predicate_name: name)
    end

    # Run the block under the cache mutex when thread-safe mode is on.
    # Re-entrant: a predicate that calls another predicate on the same core
    # (or clears its cache) already holds the lock, so it runs the block
    # directly instead of raising ThreadError on a recursive lock.
    def synchronize_cache(&block)
      return yield unless @thread_safe
      return yield if @cache_mutex.owned?

      @cache_mutex.synchronize(&block)
    end

    def evaluate_and_cache(predicate, state, cache_key)
      EvaluationCache.skip_enclosing_writes unless cache_key
      revision = EvaluationCache.revision
      result = predicate.call(state)
      store_in_cache(cache_key, result) if cache_key && revision == EvaluationCache.revision
      result
    end

    # Hash the typed snapshot, preserving Ruby keys and values. Opaque objects
    # and deeply nested or cyclic containers are evaluated without memoization.
    def create_cache_key(name, state)
      catch(:predicate_uncacheable_state) do
        snapshot = cache_value(state, {}.compare_by_identity, 0)
        return [name, Digest::SHA256.digest(Marshal.dump(snapshot))]
      end
      nil
    rescue TypeError, ArgumentError
      # Some native values (e.g. Time with a custom zone) cannot be dumped.
      nil
    end

    def cache_value(value, containers, depth)
      throw :predicate_uncacheable_state if depth > 64

      case value
      when Hash
        check_container(value, Hash, containers)
        throw :predicate_uncacheable_state if value.default_proc || !value.default.nil? || value.compare_by_identity?

        pairs = value.map do |key, item|
          [cache_value(key, containers, depth + 1), cache_value(item, containers, depth + 1)]
        end
        [:hash, value.frozen?, pairs.sort_by { |key, _| Marshal.dump(key) }]
      when Array
        check_container(value, Array, containers)
        [:array, value.frozen?, value.map { |item| cache_value(item, containers, depth + 1) }]
      when String, Time
        throw :predicate_uncacheable_state unless value.instance_of?(String) || value.instance_of?(Time)
        throw :predicate_uncacheable_state unless value.instance_variables.empty? && value.singleton_methods.empty?

        [value.frozen?, value]
      when Symbol, Integer, Float, TrueClass, FalseClass, NilClass
        value
      else
        throw :predicate_uncacheable_state
      end
    end

    # Only plain value trees can be canonicalized. A repeated container may
    # carry identity semantics and revisiting it can expand a shared graph.
    def check_container(value, type, containers)
      throw :predicate_uncacheable_state unless value.instance_of?(type)
      throw :predicate_uncacheable_state unless value.instance_variables.empty? && value.singleton_methods.empty?
      throw :predicate_uncacheable_state if containers.key?(value)

      containers[value] = true
    end

    # Store result in cache with size management
    # @param cache_key [String] The cache key
    # @param result [Boolean] The result to cache
    def store_in_cache(cache_key, result)
      # Implement LRU-style cache management
      if @memoized_results.size >= @cache_size_limit
        # Remove oldest 25% of entries when cache is full
        entries_to_remove = @cache_size_limit / 4
        @memoized_results.keys.first(entries_to_remove).each do |key|
          @memoized_results.delete(key)
          @cache_timestamps.delete(key) # Also remove timestamp
        end
      end

      @memoized_results[cache_key] = result
      # Track creation time if TTL enabled
      @cache_timestamps[cache_key] = Predicate::Util.now if @cache_ttl

      # Periodic cleanup of expired entries (every 100 writes)
      @cache_writes += 1
      clean_expired_cache! if @cache_ttl && (@cache_writes % 100).zero?
    end

    # Check if a cache entry is still valid (TTL check)
    # @param cache_key [String] The cache key to check
    # @return [Boolean] True if cache entry is valid (not expired)
    def cache_valid?(cache_key)
      # If no TTL configured, cache is always valid
      return true unless @cache_ttl

      # If no timestamp tracked, consider invalid (shouldn't happen, but defensive)
      return false unless @cache_timestamps.key?(cache_key)

      # Check if entry age is within TTL
      entry_age = Predicate::Util.now - @cache_timestamps[cache_key]
      entry_age <= @cache_ttl
    end

    # Clean up expired cache entries
    # Called periodically (every 100 writes) when TTL is enabled
    def clean_expired_cache!
      return unless @cache_ttl

      current_time = Predicate::Util.now
      expired_keys = []

      # Find all expired entries
      @cache_timestamps.each do |key, timestamp|
        entry_age = current_time - timestamp
        expired_keys << key if entry_age > @cache_ttl
      end

      # Remove expired entries
      expired_keys.each do |key|
        @memoized_results.delete(key)
        @cache_timestamps.delete(key)
      end
    end

    # Calculate cache hit ratio
    # @return [Float] Hit ratio between 0.0 and 1.0
    def calculate_cache_hit_ratio
      total = @cache_hits + @cache_misses
      return 0.0 if total.zero?

      (@cache_hits.to_f / total).round(3)
    end

    # Find a predicate by name (checks both direct predicates and sections)
    # @param name [Symbol, String] The predicate name
    # @return [Proc, nil] The predicate proc or nil if not found
    def find_predicate(name)
      # First check direct predicates
      return @predicates[name.to_sym] if @predicates.key?(name.to_sym)

      # Then check sections
      @sections.each_value do |section_block|
        section_predicates = {}
        section_block.call(section_predicates)
        return section_predicates[name.to_sym] if section_predicates.key?(name.to_sym)
      end

      nil
    end

    # Track performance metrics for a predicate
    # @param predicate_name [Symbol, String] The predicate name
    # @param duration [Float] Execution time in seconds
    def track_performance(predicate_name, duration)
      # Track stats unconditionally (not just when Rails is defined)
      @performance_stats[predicate_name.to_sym] ||= {
        calls: 0,
        total_time: 0.0,
        average_time: 0.0,
        min_time: Float::INFINITY,
        max_time: 0.0
      }

      stats = @performance_stats[predicate_name.to_sym]
      stats[:calls] += 1
      stats[:total_time] += duration
      stats[:average_time] = stats[:total_time] / stats[:calls]
      stats[:min_time] = [stats[:min_time], duration].min
      stats[:max_time] = [stats[:max_time], duration].max

      # Optional: Log to Rails if available
      if defined?(Rails) && Rails.respond_to?(:logger)
        Rails.logger.debug { "Predicate #{predicate_name} executed in #{duration}s" }
      end

      # Track globally if Performance module is available
      Predicate::Performance.track(predicate_name, duration) if defined?(Predicate::Performance)
    end
  end
end
