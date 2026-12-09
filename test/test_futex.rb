# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2018-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'digest'
require 'minitest/autorun'
require 'rbconfig'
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
      holder, acquired, release = hold(path)
      begin
        acquired.pop
        sleep(2)
        ex =
          assert_raises(Futex::CantLock) do
            Futex.new(path, timeout: 0.1).open
          end
        assert_includes(ex.message, "can't get exclusive access to the file", ex)
        assert_operator(ex.start, :<, Time.now - 1)
      ensure
        release << true
        reap(holder)
      end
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

  def test_rejects_file_and_lock_aliasing_the_counter
    Dir.mktmpdir do |dir|
      counts = File.join(dir, '.secret.lock.counts')
      ex =
        assert_raises(ArgumentError) do
          Futex.new(counts, lock: File.join(dir, 'secret.lock'))
        end
      assert_includes(ex.message, 'may not be used', ex)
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

  def test_recreates_counter_after_cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      Futex.new(path).open do |f|
        File.write(f, 'first')
      end
      refute_path_exists(File.join(dir, '.hey.txt.lock.counts'))
      Futex.new(path).open do |f|
        File.write(f, 'second')
      end
      assert_equal('second', File.read(path))
    end
  end

  def test_survives_different_tmpdir
    Dir.mktmpdir do |dir|
      race(dir)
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
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, '.hey.txt.lock.counts'), 'fds')
      Futex.new(File.join(dir, 'hey.txt')).open do |f|
        File.write(f, 'hey')
      end
      assert_equal('hey', File.read(File.join(dir, 'hey.txt')))
    end
  end

  def test_survives_lock_named_as_the_counter
    Dir.mktmpdir do |dir|
      acquired = File.join(dir, 'acquired')
      pid =
        boot(
          File.expand_path('../lib', __dir__), dir,
          FileUtils.mkdir_p(File.join(dir, 'tmp-a')).first,
          ['try', File.join(dir, 'futex'), '', File.join(dir, 'release'), acquired, '2']
        )
      begin
        wait(pid, 15, 'a futex whose lock is named like the counter must not deadlock')
        assert_path_exists(acquired, 'the futex must acquire the lock and finish')
      ensure
        kill(pid)
      end
    end
  end

  def test_survives_old_counter_name_used_as_a_file
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'data.txt')
      holder, acquired, release = hold(path)
      begin
        acquired.pop
        Futex.new(File.join(dir, 'futex.lock')).open do |f|
          File.write(f, 'text')
        end
        assert_raises(Futex::CantLock) do
          Futex.new(path, timeout: 0.1, sleep: 0.01).open
        end
        assert_raises(Futex::CantLock) do
          Futex.new(path, timeout: 0.1, sleep: 0.01).open
        end
        assert_includes(File.read("#{path}.lock"), '-ex/', 'the held lock must keep the badge of its holder')
      ensure
        release << true
        reap(holder)
      end
    end
  end

  private

  def race(dir)
    lib = File.expand_path('../lib', __dir__)
    path = File.join(dir, 'data.txt')
    lock = "#{path}.lock"
    homes = %w[a b c d].map { |n| FileUtils.mkdir_p(File.join(dir, "tmp-#{n}")).first }
    held = File.join(dir, 'held')
    release = File.join(dir, 'release')
    acquired = File.join(dir, 'acquired')
    holder = nil
    begin
      holder = boot(lib, dir, homes[0], ['hold', path, held, release, acquired, '60'])
      await(held, 'holder failed to acquire the lock')
      inode = File.stat(lock).ino
      contender(lib, dir, homes[1], path, release, acquired, '1', 'first contender took the lock')
      assert_equal(inode, File.stat(lock).ino)
      contender(lib, dir, homes[2], path, release, acquired, '2', 'second contender took the lock')
      assert_equal(inode, File.stat(lock).ino)
      File.write(release, 'go')
      wait(holder)
      wait(boot(lib, dir, homes[3], ['try', path, '', release, acquired, '5']))
      await(acquired, 'late contender failed to acquire the released lock')
    ensure
      kill(holder)
    end
  end

  def boot(lib, dir, home, args)
    worker = File.join(dir, 'worker.rb')
    File.write(worker, script) unless File.exist?(worker)
    Process.spawn({ 'TMPDIR' => home }, RbConfig.ruby, '-I', lib, worker, *args)
  end

  def script
    <<~RUBY
      require 'tmpdir'
      require 'futex'
      mode, path, held, release, acquired, timeout = ARGV
      if mode == 'hold'
        Futex.new(path).open do
          File.write(held, Process.pid.to_s)
          sleep(0.05) until File.exist?(release)
        end
      else
        begin
          Futex.new(path, timeout: Float(timeout), sleep: 0.01).open do
            File.write(acquired, Process.pid.to_s)
          end
        rescue Futex::CantLock
          nil
        end
      end
    RUBY
  end

  def contender(lib, dir, home, path, release, acquired, timeout, msg)
    wait(boot(lib, dir, home, ['try', path, '', release, acquired, timeout]))
    refute_path_exists(acquired, msg)
  end

  def wait(pid, seconds = nil, msg = 'the child did not finish in time')
    status = nil
    deadline = seconds ? Time.now + seconds : nil
    until status
      _, status = Process.waitpid2(pid, Process::WNOHANG)
      raise(StandardError, msg) if status.nil? && deadline && Time.now > deadline
      sleep(0.05) if status.nil?
    end
    assert_equal(0, status.exitstatus)
  end

  def kill(pid)
    return if pid.nil?
    Process.kill('KILL', pid)
    Process.waitpid(pid)
  rescue Errno::ESRCH, Errno::ECHILD
    nil
  end

  def await(file, msg)
    deadline = Time.now + 10
    sleep(0.05) until File.exist?(file) || Time.now > deadline
    assert_path_exists(file, msg)
  end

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

  def hash(text)
    Digest::SHA256.hexdigest(text)
  end
end
