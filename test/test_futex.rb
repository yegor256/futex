# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2018-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'digest'
require 'minitest/autorun'
require 'securerandom'
require 'threads'
require 'tmpdir'
require_relative '../lib/futex'

# Futex test.
# Author:: Yegor Bugayenko (yegor256@gmail.com)
# Copyright:: Copyright (c) 2018-2026 Yegor Bugayenko
# License:: MIT
class FutexTest < Minitest::Test
  def test_syncs_access_to_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'a/b/c/file.txt')
      Threads.new(2).assert do |_, r|
        Futex.new(path, logging: true).open do |f|
          text = "op no.#{r}"
          File.write(f, text)
          assert_equal(text, File.read(f))
        end
      end
    end
  end

  def test_syncs_read_only_access_to_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'file.txt')
      text = 'Hello, world!'
      File.write(path, text)
      Threads.new(2).assert do
        Futex.new(path).open(false) do |f|
          assert_equal(text, File.read(f))
        end
      end
    end
  end

  def test_syncs_access_to_file_in_slow_motion
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'a/b/c/file.txt')
      Threads.new(20).assert(200) do |_, r|
        Futex.new(path).open do |f|
          text = "op no.#{r}"
          File.write(f, text)
          sleep(0.01)
          assert_equal(text, File.read(f))
        end
      end
    end
  end

  def test_raises_if_cant_lock
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'the/simple/file.txt')
      Thread.start do
        Futex.new(path).open do
          sleep(10)
        end
      end
      sleep(2)
      ex =
        assert_raises(Futex::CantLock) do
          Futex.new(path, timeout: 0.1).open
        end
      assert_includes(ex.message, "can't get exclusive access to the file", ex)
      assert_operator(ex.start, :<, Time.now - 1)
    end
  end

  def test_waits_with_integer_sleep_above_one_second
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'a/b/file.txt')
      holder, acquired, release = hold(path)
      contender = nil
      begin
        acquired.pop
        assert_raises(Futex::CantLock) do
          Futex.new(path, sleep: 2, timeout: 5).open
        end
        outcome = Queue.new
        contender =
          Thread.start do
            begin
              Futex.new(path, sleep: 2, timeout: 10).open do |f|
                File.write(f, 'done')
              end
              outcome << :acquired
            rescue StandardError => e
              outcome << e
            end
          end
        release << true
        assert_equal(:acquired, outcome.pop)
        assert_equal('done', File.read(path))
      ensure
        release << true
        reap(holder, contender)
      end
    end
  end

  def test_raises_if_cant_lock_with_big_sleep
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'a/b/file.txt')
      holder, acquired, release = hold(path)
      begin
        acquired.pop
        ex =
          assert_raises(Futex::CantLock) do
            Futex.new(path, sleep: 1.5, timeout: 2).open
          end
        assert_includes(ex.message, "can't get exclusive access to the file", ex)
      ensure
        release << true
        reap(holder)
      end
    end
  end

  def test_rejects_non_positive_sleep
    Dir.mktmpdir do |dir|
      [0, -1, -0.5].each do |s|
        ex =
          assert_raises(ArgumentError) do
            Futex.new(File.join(dir, 'file.txt'), sleep: s)
          end
        assert_includes(ex.message, "sleep must be a positive number, but #{s.inspect} given", ex)
      end
    end
  end

  def test_times_out_using_monotonic_clock
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'a/b/c/file.txt')
      Futex.new(path).open do
        real = Process.method(:clock_gettime)
        origin = real.call(Process::CLOCK_MONOTONIC)
        reads = 0
        Process.define_singleton_method(:clock_gettime) do |*_args|
          reads += 1
          reads == 1 ? origin : origin + 100
        end
        started = nil
        ex = nil
        begin
          started = Time.now
          ex = Thread.new do
            begin
              Futex.new(path, timeout: 16).open
            rescue Futex::CantLock => e
              e
            end
          end.value
        ensure
          Process.define_singleton_method(:clock_gettime, real)
        end
        took = Time.now - started
        assert_instance_of(Futex::CantLock, ex)
        assert_includes(ex.message, "can't get exclusive access", ex)
        assert_operator(took, :<, 8, "waited #{took.round(2)}s despite the monotonic clock jump")
      end
    end
  end

  def test_exclusive_and_shared_locking
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'g/e/f/file.txt')
      Threads.new(20).assert(1000) do |_, r|
        if (r % 50).zero?
          Futex.new(path).open do |f|
            text = SecureRandom.hex(1024)
            hash = hash(text)
            File.write(f, "#{text} #{hash}")
          end
        end
        Futex.new(path).open(false) do |f|
          if File.exist?(f)
            text, hash = File.read(f, text).split
            assert_equal(hash, hash(text))
          end
        end
      end
    end
  end

  def test_exclusive_and_shared_locking_in_processes
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'g/e/f/file.txt')
      10.times do
        Process.fork do
          Threads.new(20).assert(1000) do |_, r|
            if (r % 50).zero?
              Futex.new(path).open do |f|
                text = SecureRandom.hex(1024)
                hash = hash(text)
                File.write(f, "#{text} #{hash}")
              end
            end
            Futex.new(path).open(false) do |f|
              if File.exist?(f)
                text, hash = File.read(f, text).split
                assert_equal(hash, hash(text))
              end
            end
          end
          exit!(0)
        end
      end
      Process.waitall.each do |p, e|
        raise(StandardError, "Failed in PID ##{p}: #{e}") unless e.exitstatus.zero?
      end
    end
  end

  def test_cleans_up_the_mess
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open do |f|
        File.write(f, 'hey')
        FileUtils.rm(f)
      end
      assert_equal(2, Dir.new(dir).count)
    end
  end

  def test_sets_thread_vars
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open do |f|
        assert_equal("#{f}.lock", Thread.current.thread_variable_get(:futex_lock))
        assert_includes(Thread.current.thread_variable_get(:futex_badge), '-ex/nil')
      end
    end
  end

  def test_removes_thread_vars
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open
      assert_nil(Thread.current.thread_variable_get(:futex_lock))
    end
  end

  def test_restores_thread_vars_after_nested_lock
    Dir.mktmpdir do |dir|
      outer = File.join(dir, 'outer.txt')
      inner = File.join(dir, 'inner.txt')
      Futex.new(outer).open do |o|
        Futex.new(inner).open do |i|
          assert_equal("#{i}.lock", Thread.current.thread_variable_get(:futex_lock))
        end
        assert_equal("#{o}.lock", Thread.current.thread_variable_get(:futex_lock))
        assert_includes(Thread.current.thread_variable_get(:futex_badge), '-ex/nil')
      end
    end
  end

  def test_clears_vars_after_nested_locks_release
    Dir.mktmpdir do |dir|
      outer = File.join(dir, 'outer.txt')
      inner = File.join(dir, 'inner.txt')
      Futex.new(outer).open do
        Futex.new(inner).open
      end
      assert_equal(
        { futex_lock: nil, futex_badge: nil, futex_cycle: nil, futex_time: nil },
        %i[futex_lock futex_badge futex_cycle futex_time].to_h do |key|
          [key, Thread.current.thread_variable_get(key)]
        end
      )
      refute_path_exists("#{outer}.lock")
      refute_path_exists("#{inner}.lock")
    end
  end

  def test_restores_vars_after_inner_raises
    Dir.mktmpdir do |dir|
      outer = File.join(dir, 'outer.txt')
      inner = File.join(dir, 'inner.txt')
      Futex.new(outer).open do |o|
        assert_raises(StandardError) do
          Futex.new(inner).open do
            raise(StandardError, 'boom')
          end
        end
        assert_equal("#{o}.lock", Thread.current.thread_variable_get(:futex_lock))
        assert_includes(Thread.current.thread_variable_get(:futex_badge), '-ex/nil')
      end
    end
  end

  def test_restores_vars_after_inner_cant_lock
    Dir.mktmpdir do |dir|
      outer = File.join(dir, 'outer.txt')
      inner = File.join(dir, 'inner.txt')
      holder, acquired, release = hold(inner)
      begin
        acquired.pop
        Futex.new(outer).open do |o|
          assert_raises(Futex::CantLock) do
            Futex.new(inner, timeout: 0.1).open
          end
          assert_equal("#{o}.lock", Thread.current.thread_variable_get(:futex_lock))
          assert_equal(
            { futex_cycle: nil, futex_time: nil },
            %i[futex_cycle futex_time].to_h do |key|
              [key, Thread.current.thread_variable_get(key)]
            end
          )
        end
      ensure
        release << true
        reap(holder)
      end
    end
  end

  def test_saves_calling_file_name_in_lock
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open do |f|
        badge = File.read("#{f}.lock")
        assert_includes(badge, 'test/test_futex.rb:', badge)
      end
    end
  end

  def test_works_without_block_given
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open
    end
  end

  def test_works_with_broken_counts_file
    File.write(Futex::COUNTS, 'fds')
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open do |f|
        refute_path_exists(f)
      end
    end
  end

  def test_does_not_delete_held_lock_via_alias
    Dir.mktmpdir do |dir|
      real = File.join(dir, 'real')
      Dir.mkdir(real)
      link = File.join(dir, 'link')
      File.symlink(real, link)
      target = File.join(real, 'file.txt')
      lock = "#{target}.lock"
      holder, acquired, release = hold(target)
      begin
        acquired.pop
        [File.join(link, 'file.txt.lock'), File.join(dir, 'link', '..', 'real', 'file.txt.lock')].each do |alt|
          bounces(lock, alt, target)
        end
      ensure
        release << true
        reap(holder)
      end
    end
  end

  def test_keeps_lock_when_holder_leaves_waiter
    Dir.mktmpdir do |dir|
      real = File.join(dir, 'real')
      Dir.mkdir(real)
      link = File.join(dir, 'link')
      File.symlink(real, link)
      target = File.join(real, 'file.txt')
      lock = "#{target}.lock"
      holder, acquired, release = hold(target)
      outcome = Queue.new
      finish = Queue.new
      waiter = nil
      begin
        acquired.pop
        waiter = knock(File.join(link, 'file.txt.lock'), target, outcome, finish)
        assert(waits? { refs(lock) >= 2 }, 'waiter did not register in the counts file')
        release << true
        hands(lock, target, outcome)
      ensure
        finish << true
        release << true
        reap(holder, waiter)
      end
    end
  end

  def test_keeps_held_lock_when_open_fails
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'file.txt')
      lock = "#{path}.lock"
      locked = Queue.new
      release = Queue.new
      done = Queue.new
      ino = Queue.new
      Thread.start do
        Futex.new(path).open do
          locked << true
          release.pop
        end
        done << true
      end
      locked.pop
      ino << File.stat(lock).ino
      stubber =
        Module.new do
          define_method(:open) do |*args, **kwargs, &blk|
            raise(Errno::EMFILE) if args.first.to_s == lock
            super(*args, **kwargs, &blk)
          end
        end
      begin
        File.singleton_class.prepend(stubber)
        assert_raises(Errno::EMFILE) { Futex.new(path, timeout: 0.1).open }
      ensure
        stubber.remove_method(:open)
      end
      assert_equal([ino.pop, 1], [File.stat(lock).ino, JSON.parse(File.read(Futex::COUNTS))[File.absolute_path(lock)]])
      assert_raises(Futex::CantLock) { Futex.new(path, timeout: 0.1).open }
      release << true
      done.pop
    end
  end

  private

  # Starts a background thread that acquires the lock at +path+ and keeps
  # it until something is pushed into the release queue. Returns the holder
  # thread together with two latches: the first one signals that the lock
  # has been acquired, the second one releases it.
  def hold(path)
    acquired = Queue.new
    release = Queue.new
    [
      Thread.start do
        Futex.new(path).open do
          acquired << true
          release.pop
        end
      end,
      acquired,
      release
    ]
  end

  # Joins every given thread (up to 15 seconds each) and kills those that
  # are still alive, so no thread outlives the test and keeps using files
  # that are about to be deleted by the temporary directory cleanup.
  def reap(*threads)
    threads.compact.each do |thread|
      thread.join(15)
      thread.kill if thread.alive?
    end
  end

  def bounces(lock, alt, target)
    before = File.stat(lock).ino
    assert_raises(Futex::CantLock) do
      Futex.new(target, lock: alt, timeout: 0.3).open
    end
    assert_path_exists(lock)
    assert_equal(before, File.stat(lock).ino)
    assert_raises(Futex::CantLock) do
      Futex.new(target, timeout: 0.3).open
    end
    assert_equal(before, File.stat(lock).ino)
  end

  def knock(alt, target, outcome, finish)
    Thread.start do
      begin
        Futex.new(target, lock: alt, timeout: 15).open do
          outcome << :acquired
          finish.pop
        end
      rescue StandardError => e
        outcome << e
      end
    end
  end

  def hands(lock, target, outcome)
    before = File.stat(lock).ino
    assert_equal(:acquired, outcome.pop)
    assert_raises(Futex::CantLock) do
      Futex.new(target, timeout: 0.5).open
    end
    assert_path_exists(lock)
    assert_equal(before, File.stat(lock).ino, "was #{before}")
  end

  def refs(path)
    JSON.parse(File.read(Futex::COUNTS)).sum do |key, value|
      begin
        File.realpath(key) == File.realpath(path) ? value : 0
      rescue Errno::ENOENT
        0
      end
    end
  rescue Errno::ENOENT, JSON::ParserError
    0
  end

  def waits?(seconds = 5)
    deadline = Time.now + seconds
    until yield
      return false if Time.now > deadline
      sleep(0.01)
    end
    true
  end

  def hash(text)
    Digest::SHA256.hexdigest(text)
  end
end
