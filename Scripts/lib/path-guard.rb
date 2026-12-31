#!/usr/bin/ruby
# frozen_string_literal: true

# Shared offline path-safety and real-account ~/.kube isolation helper for K9k
# tooling scripts. Can be required as a library (`require_relative`) or invoked
# directly as a CLI (`ruby Scripts/lib/path-guard.rb <command> ...`).
#
# CRITICAL: Ruby's `Dir.home` returns ENV["HOME"] when HOME is overridden.
# Always include `Etc.getpwuid(Process.uid)&.dir` so disposable/test scripts
# running under a temporary HOME still refuse paths under the real account's
# ~/.kube directory without ever calling stat/realpath on real ~/.kube.

require "etc"

module K9kPathGuard
  module_function

  def strip_os_root_symlink(path)
    result = path.to_s
    [%w[/tmp private/tmp /private/tmp], %w[/var private/var /private/var]].each do |link, target, repl|
      next unless File.symlink?(link) && File.readlink(link) == target

      if result == link
        result = repl
        break
      elsif result.start_with?("#{link}/")
        result = "#{repl}#{result[link.length..]}"
        break
      end
    end

    # Normalize macOS APFS data-volume firmlink prefix so
    # /System/Volumes/Data/Users/... compares equal to /Users/...
    if result == "/System/Volumes/Data"
      "/"
    elsif result.start_with?("/System/Volumes/Data/")
      result.delete_prefix("/System/Volumes/Data")
    else
      result
    end
  end

  def normalize_for_compare(path)
    normalized = strip_os_root_symlink(path)
    normalized = normalized.sub(%r{/+\z}, "") unless normalized == "/"
    normalized = "/" if normalized.empty?
    RUBY_PLATFORM.include?("darwin") ? normalized.downcase : normalized
  end

  def path_within?(candidate, directory)
    cand = normalize_for_compare(candidate)
    dir = normalize_for_compare(directory)
    return cand.start_with?("/") if dir == "/"

    cand == dir || cand.start_with?("#{dir}/")
  end

  def real_account_home
    entry = Etc.getpwuid(Process.uid)
    dir = entry&.dir
    return nil if dir.nil? || dir.strip.empty?

    dir
  rescue ArgumentError, StandardError
    nil
  end

  def account_home_dirs
    [ENV["HOME"], real_account_home]
      .compact
      .map(&:strip)
      .reject(&:empty?)
      .uniq
  end

  def canonical_real_path(raw_path)
    expanded = File.expand_path(raw_path)
    tail = []
    cursor = expanded
    until File.exist?(cursor) || File.symlink?(cursor)
      parent = File.dirname(cursor)
      break if parent == cursor

      tail.unshift(File.basename(cursor))
      cursor = parent
    end
    base = File.exist?(cursor) ? File.realpath(cursor) : strip_os_root_symlink(cursor)
    base = strip_os_root_symlink(base)
    tail.empty? ? base : File.join(base, *tail)
  end

  def reject_symlinks_in_path!(raw_path, label, &fail_cb)
    fail_cb ||= ->(msg) { warn "path-guard: #{msg}"; exit 1 }

    fail_cb.call("#{label} must not be empty.") if raw_path.nil? || raw_path.strip.empty?
    fail_cb.call("#{label} must be a single path, not a colon-delimited list.") if raw_path.include?(":")
    fail_cb.call("#{label} contains invalid NUL or newline characters.") if raw_path.match?(/[\0\r\n]/)

    # Walk uncollapsed path segments BEFORE resolving ".." so a symlink followed
    # by ".." (e.g. symlink_dir/../target) is rejected instead of collapsed.
    uncollapsed =
      if raw_path.start_with?("/")
        strip_os_root_symlink(raw_path)
      else
        File.join(strip_os_root_symlink(Dir.pwd), raw_path)
      end

    stack = []
    uncollapsed.split("/").each do |segment|
      next if segment.empty? || segment == "."

      if segment == ".."
        stack.pop
        next
      end

      stack << segment
      current = "/#{stack.join('/')}"
      begin
        stat = File.lstat(current)
        fail_cb.call("Refusing symlink component in #{label}: #{current}") if stat.symlink?
      rescue Errno::ENOENT
        # Remaining non-existent components cannot be symlinks; keep walking in
        # case a later ".." steps back into an existing symlinked ancestor.
        next
      rescue SystemCallError => e
        fail_cb.call("Cannot inspect #{label} component #{current}: #{e.message}")
      end
    end
  end

  def forbidden_kube_roots(follow_env_home_kube_symlink: false)
    real_acct = real_account_home
    env_home = ENV["HOME"]
    roots = []

    account_home_dirs.each do |home_dir|
      lexical_home = strip_os_root_symlink(File.expand_path(home_dir))
      roots << File.join(lexical_home, ".kube")

      # Never call File.exist?/File.lstat directly on the real account's ~/.kube;
      # derive its canonical prefix from the home directory itself only.
      if File.directory?(home_dir)
        begin
          resolved_home = strip_os_root_symlink(File.realpath(home_dir))
          roots << File.join(resolved_home, ".kube")
        rescue SystemCallError
          nil
        end
      end

      if follow_env_home_kube_symlink && env_home && home_dir == env_home && home_dir != real_acct
        user_kube = File.join(home_dir, ".kube")
        begin
          if File.symlink?(user_kube)
            resolved_home = File.directory?(home_dir) ? File.realpath(home_dir) : lexical_home
            link_target = File.expand_path(File.readlink(user_kube), resolved_home)
            roots << canonical_real_path(link_target)
          end
          roots << canonical_real_path(user_kube)
        rescue SystemCallError
          nil
        end
      end
    end

    roots.uniq
  end

  def reject_if_in_kube!(raw_path, label, canonical_path: nil, follow_env_home_kube_symlink: false, &fail_cb)
    fail_cb ||= ->(msg) { warn "path-guard: #{msg}"; exit 1 }

    lexical = strip_os_root_symlink(File.expand_path(raw_path))
    roots = forbidden_kube_roots(follow_env_home_kube_symlink: follow_env_home_kube_symlink)

    roots.each do |kube_root|
      if path_within?(lexical, kube_root)
        fail_cb.call("Refusing #{label} inside user HOME/.kube (#{raw_path}).")
      end
      if canonical_path && path_within?(canonical_path, kube_root)
        fail_cb.call("Refusing #{label} inside user HOME/.kube (#{canonical_path}).")
      end
    end
  end

  def validate_executable!(raw_path, label, &fail_cb)
    fail_cb ||= ->(msg) { warn "path-guard: #{msg}"; exit 1 }

    reject_symlinks_in_path!(raw_path, label, &fail_cb)
    reject_if_in_kube!(raw_path, label, &fail_cb)

    begin
      stat = File.lstat(raw_path)
    rescue Errno::ENOENT
      fail_cb.call("#{label} must be a non-symlink executable regular file: #{raw_path}")
    rescue SystemCallError => e
      fail_cb.call("Cannot inspect #{label} (#{raw_path}): #{e.message}")
    end

    if stat.symlink? || !stat.file? || !File.executable?(raw_path)
      fail_cb.call("#{label} must be a non-symlink executable regular file: #{raw_path}")
    end

    real = strip_os_root_symlink(File.realpath(raw_path))
    reject_if_in_kube!(raw_path, label, canonical_path: real, &fail_cb)
    real
  end
end

if __FILE__ == $PROGRAM_NAME
  command = ARGV.shift
  case command
  when "validate-executable"
    unless ARGV.length == 2
      warn "usage: path-guard.rb validate-executable <path> <label>"
      exit 1
    end
    puts K9kPathGuard.validate_executable!(ARGV[0], ARGV[1])
  when "real-home"
    home = K9kPathGuard.real_account_home
    if home.nil? || home.empty?
      warn "path-guard: unable to determine real account home directory"
      exit 1
    end
    puts home
  else
    warn "path-guard: unknown command '#{command}'. Expected: validate-executable | real-home"
    exit 1
  end
end
