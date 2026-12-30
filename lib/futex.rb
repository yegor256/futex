# frozen_string_literal: true

# SPDX-FileCopyrightText: Copyright (c) 2018-2026 Yegor Bugayenko
# SPDX-License-Identifier: MIT

require 'fileutils'
require 'json'
require 'singleton'
require 'time'

# Futex (file mutex) is a fine-grained mutex that uses a file, not an entire
# thread, like <tt>Mutex</tt> does. Use it like this:
#
#  require 'futex'
#  Futex.new('/tmp/my-file.txt').open do |f|
#    IO.write(f, 'Hello, world!')
#  end
#
# The file <tt>/tmp/my-file.txt.lock</tt> will be created and
# used as an entrance lock. If the file is already locked by another thread
# or another process, exception <tt>Futex::CantLock</tt> will be raised.
#
# If you are not planning to write to the file, to speed things up, you may
# want to get a non-exclusive access to it, by providing <tt>false</tt> to
# the method <tt>open()</tt>:
#
#  require 'futex'
#  Futex.new('/tmp/my-file.txt').open(false) do |f|
#    IO.read(f)
#  end
#
# For more information read
# {README}[https://github.com/yegor256/futex/blob/master/README.md] file.
#
# Author:: Yegor Bugayenko (yegor256@gmail.com)
# Copyright:: Copyright (c) 2018-2026 Yegor Bugayenko
# License:: MIT
class Futex
  # Exception that is raised when we can't lock because of some other
  # process that is holding the lock now. There is an encapsulated
  # <tt>start</tt> attribute of type <tt>Time</tt>, which is the modification
  # time of the lock file, that is, the moment when its current holder
  # acquired the lock, not the moment when we started waiting.
  class CantLock < StandardError
    attr_reader :start

    def initialize(msg, start)
      @start = start
      super(msg)
    end
  end

  # Raised when clients of a previous futex version are still using the
  # shared counts file, because counts kept by two incompatible protocols
  # let one side delete lock files the other side is still holding.
  class LegacyClients < StandardError; end

  COUNTS = File.join(Dir.tmpdir, 'futex.lock').freeze
  DATA = File.join(Dir.tmpdir, 'futex.counts').freeze
  SYNC = File.join(Dir.tmpdir, 'futex.sync').freeze

  # Creates a new instance of the class.
  def initialize(
    path, log: $stdout, timeout: 16, sleep: 0.005,
    lock: "#{path}.lock", logging: false
  )
    unless sleep.is_a?(Numeric) && sleep.positive?
      raise(ArgumentError, "sleep must be a positive number, but #{sleep.inspect} given")
    end
    @path = path
    @log = log
    @logging = logging
    @timeout = timeout
    @sleep = sleep
    @lock = lock
  end

  # Open the file. By default the file will be locked for exclusive access,
  # which means that absolutely no other process will be able to do the same.
  # This type of access (exclusive) is supposed to be used when you are
  # making changes to the file. However, very often you may need just to
  # read it and it's OK to let many processes do the reading at the same time,
  # provided none of them do the writing. In that case you should call this
  # method <tt>open()</tt> with <tt>false</tt> first argument, which will mean
  # "shared" access. Many threads and processes may have shared access to the
  # same lock file, but they all will stop and wait if one of them requires
  # an "exclusive" access. This mechanism is inherited from POSIX, read about
  # it <a href="http://man7.org/linux/man-pages/man2/flock.2.html">here</a>.
  def open(exclusive = true)
    FileUtils.mkdir_p(File.dirname(@lock))
    guard = admit
    step = [Integer(1 / Float(@sleep)), 1].max
    start = Time.now
    prefix = exclusive ? '' : 'non-'
    b = badge(exclusive)
    mark(b)
    acquire(@lock) do |f|
      cycle = 0
      loop do
        if f.flock((exclusive ? File::LOCK_EX : File::LOCK_SH) | File::LOCK_NB)
          Thread.current.thread_variable_set(:futex_cycle, nil)
          Thread.current.thread_variable_set(:futex_time, nil)
          break
        end
        sleep(@sleep)
        cycle += 1
        Thread.current.thread_variable_set(:futex_cycle, cycle)
        Thread.current.thread_variable_set(:futex_time, Time.now - start)
        if Time.now - start > @timeout
          raise(
            CantLock.new(
              "#{b} can't get #{prefix}exclusive access " \
              "to the file #{@path} because of the lock at #{@lock}, after #{age(start)} " \
              "of waiting: #{File.read(@lock)} (modified #{age(File.mtime(@lock))} ago)",
              File.mtime(@lock)
            )
          )
        end
        next unless (cycle % step).zero? && Time.now - start > @timeout / 2
        debug(
          "#{b} still waiting for #{prefix}exclusive " \
          "access to #{@path}, #{age(start)} already: #{File.read(@lock)} " \
          "(modified #{age(File.mtime(@lock))} ago)"
        )
      end
      debug("Locked by #{b} in #{age(start)}, #{prefix}exclusive: #{@path} (attempt no.#{cycle})")
      File.write(@lock, b)
      debug("Unlocked by #{b} in #{age(Time.now)}, #{prefix}exclusive: #{@path}")
      (block_given? ? yield(@path) : nil)
    end
  ensure
    unmark
    guard&.close
  end

  private

  def badge(exclusive)
    tname = Thread.current.name
    tname = 'nil' if tname.nil?
    "##{Process.pid}-#{exclusive ? 'ex' : 'sh'}/#{tname}[#{caller(2..2).first}]"
  end

  def mark(badge)
    Thread.current.thread_variable_set(:futex_lock, @lock)
    Thread.current.thread_variable_set(:futex_badge, badge)
  end

  def unmark
    Thread.current.thread_variable_set(:futex_cycle, nil)
    Thread.current.thread_variable_set(:futex_time, nil)
    Thread.current.thread_variable_set(:futex_lock, nil)
    Thread.current.thread_variable_set(:futex_badge, nil)
  end

  def admit
    guard = File.open(COUNTS, File::CREAT | File::RDWR)
    guard.flock(File::LOCK_SH)
    if legacy?
      guard.close
      raise(
        LegacyClients,
        "legacy futex clients still keep their reference counts in #{COUNTS}, " \
        "stop or upgrade them before locking #{@path}"
      )
    end
    guard
  end

  def age(time)
    sec = Time.now - time
    return "#{(sec * 1_000_000).round}μs" if sec < 0.001
    return "#{(sec * 1000).round}ms" if sec < 1
    return "#{sec.round(2)}s" if sec < 60
    return "#{(sec / 60).round}m" if sec < 60 * 60
    "#{(sec / 3600).round}h"
  end

  def debug(msg)
    return unless @logging
    if @log.respond_to?(:debug)
      @log.debug(msg)
    elsif @log.respond_to?(:puts)
      @log.puts(msg)
    end
  end

  def acquire(path)
    path = File.absolute_path(path)
    file = nil
    registered = false
    synchronized do
      file = File.open(path, File::CREAT | File::RDWR)
      refs = File.exist?(DATA) ? deserialize(File.read(DATA)) : {}
      refs[path] = (refs[path] || 0) + 1
      Thread.handle_interrupt(Exception => :never) do
        save(refs)
        registered = true
      end
    end
    yield(file)
  ensure
    synchronized do
      file&.close
      next unless registered
      refs = File.exist?(DATA) ? deserialize(File.read(DATA)) : {}
      count = (refs[path] || 1) - 1
      if count.zero?
        refs.delete(path)
      else
        refs[path] = count
      end
      save(refs)
      FileUtils.rm(path, force: true) if count.zero?
    end
  end

  def synchronized
    File.open(SYNC, File::CREAT | File::RDWR) do |f|
      f.flock(File::LOCK_EX)
      yield
    end
  end

  def save(refs)
    tmp = "#{DATA}.#{Process.pid}.#{Thread.current.object_id}"
    File.write(tmp, serialize(refs))
    File.rename(tmp, DATA)
  ensure
    FileUtils.rm_f(tmp)
  end

  def serialize(data)
    data.to_json
  end

  def deserialize(data)
    refs = JSON.parse(data)
    raise(JSON::ParserError, "counts at #{DATA} are corrupt") unless refs.is_a?(Hash)
    refs
  end

  def legacy?
    raw = File.read(COUNTS).strip
    return false if raw.empty?
    refs = JSON.parse(raw)
    !refs.is_a?(Hash) || !refs.empty?
  rescue JSON::ParserError
    true
  end
end
