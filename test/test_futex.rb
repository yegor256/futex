# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2018-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'digest'
require 'minitest/autorun'
require 'open3'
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

  def test_rejects_lock_that_is_the_counts_file
    Dir.mktmpdir do |dir|
      tmp = File.join(dir, 'tmp')
      work = File.join(dir, 'work')
      FileUtils.mkdir_p(tmp)
      FileUtils.mkdir_p(work)
      File.write(File.join(tmp, 'futex.lock'), '{"other":2}')
      status, out, err = sandbox(script(work, tmp))
      assert_equal(0, status, "stdout: #{out}\nstderr: #{err}")
    end
  end

  def test_rejects_symlink_to_absent_counter_file
    Dir.mktmpdir do |dir|
      tmp = File.join(dir, 'tmp')
      work = File.join(dir, 'work')
      FileUtils.mkdir_p(tmp)
      FileUtils.mkdir_p(work)
      FileUtils.ln_s(File.join(tmp, 'futex.lock'), File.join(tmp, 'alias.lock'))
      status, out, err = sandbox(dangling(work, tmp))
      assert_equal(0, status, "stdout: #{out}\nstderr: #{err}")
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

  # Spawns a Ruby child process that runs the given script, and never lets
  # it run longer than 15 seconds, so a regression back to the deadlock
  # fails the test instead of hanging the whole suite.
  def sandbox(script)
    _stdin, stdout, stderr, wait = Open3.popen3(RbConfig.ruby, '-I', File.expand_path('../lib', __dir__), '-e', script)
    if wait.join(15).nil?
      Process.kill('KILL', wait.pid)
      wait.join
      raise(StandardError, "the child process hangs: #{stderr.read}")
    end
    [wait.value.exitstatus, stdout.read, stderr.read]
  end

  # A script for the child process, which sets its temporary directory
  # to +tmp+ before loading Futex, tries to lock the counter file through
  # the default path, the direct path, a symlink and a hard link, then
  # proves the counter file stays untouched and unrelated locks work.
  def script(work, tmp)
    <<~RUBY
      ENV['TMPDIR'] = #{tmp.inspect}
      require 'tmpdir'
      require 'futex'
      counts = File.join(Dir.tmpdir, 'futex.lock')
      begin
        Futex.new(File.join(Dir.tmpdir, 'futex')).open
        abort('the default lock equal to the counter file was accepted')
      rescue ArgumentError => e
        abort('wrong error message: ' + e.message) unless e.message.include?('reserved by Futex')
      end
      [
        counts,
        File.join(Dir.tmpdir, 'alias.lock'),
        File.join(Dir.tmpdir, 'hard.lock')
      ].each_with_index do |lock, i|
        FileUtils.ln_s(counts, File.join(Dir.tmpdir, 'alias.lock')) if i == 1
        FileUtils.ln(counts, File.join(Dir.tmpdir, 'hard.lock')) if i == 2
        begin
          Futex.new(File.join(#{work.inspect}, "f\#{i}.txt"), lock: lock).open
          abort('a lock equal to the counter file was accepted')
        rescue ArgumentError => e
          abort('wrong error message: ' + e.message) unless e.message.include?('reserved by Futex')
        end
      end
      unless File.read(counts) == '{"other":2}'
        abort('the counter file changed: ' + File.read(counts))
      end
      Futex.new(File.join(#{work.inspect}, 'g.txt')).open do |f|
        File.write(f, 'ok')
      end
      unless File.read(counts) == '{"other":2}'
        abort('the counter file is broken: ' + File.read(counts))
      end
      unless File.read(File.join(#{work.inspect}, 'g.txt')) == 'ok'
        abort('an unrelated lock did not work')
      end
    RUBY
  end

  # A script for the child process, which sets its temporary directory
  # to +tmp+ before loading Futex, with the counter file NOT existing yet,
  # tries to lock through a symlink pointing at that absent counter file,
  # proves the rejection happens before the counter file is created, then
  # proves an unrelated lock still works.
  def dangling(work, tmp)
    <<~RUBY
      ENV['TMPDIR'] = #{tmp.inspect}
      require 'tmpdir'
      require 'futex'
      counts = File.join(Dir.tmpdir, 'futex.lock')
      abort('the counter file was pre-created') if File.exist?(counts)
      begin
        Futex.new(File.join(#{work.inspect}, 'f.txt'), lock: File.join(Dir.tmpdir, 'alias.lock')).open
        abort('a dangling symlink to the counter file was accepted')
      rescue ArgumentError => e
        abort('wrong error message: ' + e.message) unless e.message.include?('reserved by Futex')
      end
      abort('the counter file was created before the rejection') if File.exist?(counts)
      Futex.new(File.join(#{work.inspect}, 'g.txt')).open do |f|
        File.write(f, 'ok')
      end
      unless File.read(File.join(#{work.inspect}, 'g.txt')) == 'ok'
        abort('an unrelated lock did not work')
      end
    RUBY
  end

  def hash(text)
    Digest::SHA256.hexdigest(text)
  end
end
