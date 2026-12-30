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

  def test_rejects_broken_counts_file
    ['fds', '{"a":1'].each do |content|
      File.write(Futex::DATA, content)
      Dir.mktmpdir do |dir|
        assert_raises(JSON::ParserError) do
          Futex.new(File.join(dir, 'hey.txt')).open
        end
        assert_equal(content, File.read(Futex::DATA))
      end
    end
  ensure
    FileUtils.rm_f(Futex::DATA)
  end

  def test_rejects_empty_counts_file
    File.write(Futex::DATA, '')
    Dir.mktmpdir do |dir|
      assert_raises(JSON::ParserError) do
        Futex.new(File.join(dir, 'hey.txt')).open
      end
      assert_path_exists(Futex::DATA)
      assert_equal('', File.read(Futex::DATA))
    end
  ensure
    FileUtils.rm_f(Futex::DATA)
  end

  def test_keeps_held_lock_when_counts_are_corrupt
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      assert_raises(JSON::ParserError) do
        Futex.new(path).open do
          File.write(Futex::DATA, 'fds')
        end
      end
      assert_path_exists("#{path}.lock")
      assert_equal('fds', File.read(Futex::DATA))
    end
  ensure
    FileUtils.rm_f(Futex::DATA)
  end

  def test_initializes_counts_when_data_absent
    FileUtils.rm_f(Futex::DATA)
    Dir.mktmpdir do |dir|
      Futex.new(File.join(dir, 'hey.txt')).open do |f|
        File.write(f, 'hey')
        assert_path_exists(Futex::DATA)
        assert_instance_of(Hash, JSON.parse(File.read(Futex::DATA)))
      end
    end
  end

  def test_keeps_reference_when_publication_fails
    cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      lock = "#{path}.lock"
      holder, acquired, release = hold(path)
      begin
        acquired.pop
        assert_equal(
          'disk full',
          assert_raises(IOError) do
            fake_client(path, 'disk full').open
          end.message
        )
        assert_equal({ lock => 1 }, JSON.parse(File.read(Futex::DATA)))
      ensure
        release << true
        reap(holder)
        cleanup
      end
    end
  end

  def test_keeps_waiter_on_the_same_inode
    cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      lock = "#{path}.lock"
      holder, acquired, release = hold(path)
      got = Queue.new
      waiter = nil
      begin
        acquired.pop
        assert_raises(IOError) do
          fake_client(path, 'disk full').open
        end
        waiter =
          Thread.start do
            Futex.new(path, timeout: 30).open do
              got << File.stat(lock).ino
              File.write(path, 'done')
            end
          end
        await(JSON.parse(File.read(Futex::DATA)), lock, 2)
        release << true
        assert_equal(File.stat(lock).ino, got.pop)
        waiter.join(15)
        assert_equal('done', File.read(path))
      ensure
        release << true
        reap(holder, waiter)
        cleanup
      end
    end
  end

  def test_keeps_lock_when_decrement_fails
    cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      lock = "#{path}.lock"
      client = Futex.new(path)
      begin
        assert_raises(IOError) do
          client.open do
            client.define_singleton_method(:save) { |_refs| raise(IOError, 'interrupted') }
          end
        end
        assert_path_exists(lock)
        assert_equal({ lock => 1 }, JSON.parse(File.read(Futex::DATA)))
      ensure
        cleanup
      end
    end
  end

  def test_rejects_new_client_on_legacy_clients
    cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      lock = "#{path}.lock"
      holder = fake_lock(lock)
      holder.flock(File::LOCK_EX)
      begin
        rejects(path, lock)
      ensure
        fake_unlock(holder, lock)
        cleanup
      end
    end
  end

  def test_rejects_new_client_on_legacy_waiter
    cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      lock = "#{path}.lock"
      holder = fake_lock(lock)
      holder.flock(File::LOCK_EX)
      waiter, ready, release = fake_waiter(lock)
      begin
        await(fake_counts, lock, 2)
        rejects(path, lock)
        fake_unlock(holder, lock)
        assert_equal(File.stat(lock).ino, ready.pop)
        rejects(path, lock)
      ensure
        release << true
        reap(waiter)
        cleanup
      end
    end
  end

  def test_locks_after_legacy_clients_drain
    cleanup
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'hey.txt')
      lock = "#{path}.lock"
      holder = fake_lock(lock)
      holder.flock(File::LOCK_EX)
      fake_unlock(holder, lock)
      refute_path_exists(lock)
      Futex.new(path).open do |f|
        File.write(f, 'after transition')
        assert_path_exists(Futex::DATA)
      end
      assert_empty(JSON.parse(File.read(Futex::DATA)))
    end
  ensure
    cleanup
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

  def hash(text)
    Digest::SHA256.hexdigest(text)
  end

  def fake_client(path, message)
    client = Futex.new(path)
    client.define_singleton_method(:save) { |_refs| raise(IOError, message) }
    client
  end

  def await(refs, lock, count)
    100.times do
      break if refs[lock] == count
      sleep(0.05)
    end
  end

  def fake_counts
    raw = File.read(Futex::COUNTS)
    raw.empty? ? {} : JSON.parse(raw)
  end

  def fake_lock(lock)
    file = nil
    File.open(Futex::COUNTS, File::CREAT | File::RDWR) do |counts|
      counts.flock(File::LOCK_EX)
      file = File.open(lock, File::CREAT | File::RDWR)
      path = File.absolute_path(lock)
      refs = fake_counts
      refs[path] = (refs[path] || 0) + 1
      File.write(Futex::COUNTS, refs.to_json)
    end
    file
  end

  def fake_unlock(file, lock)
    File.open(Futex::COUNTS, File::CREAT | File::RDWR) do |counts|
      counts.flock(File::LOCK_EX)
      file.close
      path = File.absolute_path(lock)
      refs = fake_counts
      refs[path] = (refs[path] || 1) - 1
      if refs[path].zero?
        FileUtils.rm(lock, force: true)
        refs.delete(path)
      end
      File.write(Futex::COUNTS, refs.to_json)
    end
  end

  def fake_waiter(lock)
    ready = Queue.new
    release = Queue.new
    [
      Thread.start do
        fd = fake_lock(lock)
        fd.flock(File::LOCK_EX)
        ready << File.stat(lock).ino
        release.pop
        fake_unlock(fd, lock)
      end,
      ready,
      release
    ]
  end

  def rejects(path, lock)
    before = { data: snapshot, inode: File.stat(lock).ino }
    ex =
      assert_raises(Futex::LegacyClients) do
        Futex.new(path, timeout: 0.5).open
      end
    assert_includes(ex.message, 'legacy', ex)
    assert_equal(before[:data], snapshot)
    assert_equal(before[:inode], File.stat(lock).ino)
  end

  def cleanup
    FileUtils.rm_f(Futex::DATA)
    FileUtils.rm_f(Futex::COUNTS)
    FileUtils.rm_f(Futex::SYNC)
  end

  def snapshot
    File.exist?(Futex::DATA) ? File.read(Futex::DATA) : 'absent'
  end
end
