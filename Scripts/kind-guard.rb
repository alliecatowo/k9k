#!/usr/bin/ruby
# Strict offline safety guard for K9k's disposable Kind scripts.
# Runs BEFORE any kind, kubectl, or k9k-core invocation to reject symlinks,
# path aliasing, user ~/.kube exposure, proxy overrides, remote/ambiguous
# contexts or endpoints, exec/external auth, and non-disposable clusters.
# Never prints kubeconfig credentials, tokens, or certificate data.

require "yaml"
require "psych"
require "pathname"

PROXY_ENV_VARS = %w[
  HTTP_PROXY HTTPS_PROXY ALL_PROXY
  http_proxy https_proxy all_proxy
].freeze

KUBE_OVERRIDE_ENV_VARS = %w[
  KUBERNETES_MASTER
  KUBERNETES_SERVICE_HOST
  KUBERNETES_SERVICE_PORT
  KUBECTL_CONTEXT
  KUBECTL_CLUSTER
  KUBECTL_USER
  KUBECTL_SERVER
].freeze

FORBIDDEN_CLUSTER_KEYS = %w[
  proxy-url
  proxyURL
  certificate-authority
].freeze

FORBIDDEN_USER_KEYS = %w[
  exec
  auth-provider
  authProvider
  impersonate
  impersonate-uid
  impersonate-groups
  impersonate-user-extra
  tokenFile
  token-file
  client-certificate
  client-key
  username
  password
].freeze

LOOPBACK_HTTPS_RE = %r{\Ahttps://(?:\[::1\]|127\.0\.0\.1):(\d{1,5})/?\z}.freeze

def fail_guard(message)
  warn "kind-guard: #{message}"
  exit 1
end

def strip_os_root_symlink(expanded)
  # macOS aliases /tmp -> private/tmp and /var -> private/var at the root.
  # Normalize only those two exact system links before checking user symlinks.
  [%w[/tmp private/tmp /private/tmp], %w[/var private/var /private/var]].each do |link, target, replacement|
    next unless File.symlink?(link) && File.readlink(link) == target

    if expanded == link
      return replacement
    elsif expanded.start_with?("#{link}/")
      return "#{replacement}#{expanded[link.length..]}"
    end
  end
  expanded
end

def reject_symlinks_in_path(raw_path, label)
  fail_guard("#{label} must not be empty.") if raw_path.nil? || raw_path.strip.empty?
  fail_guard("#{label} must be a single path, not a colon-delimited list.") if raw_path.include?(":")
  fail_guard("#{label} contains invalid NUL or newline characters.") if raw_path.match?(/[\0\r\n]/)

  # Walk uncollapsed path segments BEFORE resolving ".." so a symlink followed by
  # ".." (e.g. symlink_dir/../target) is rejected instead of lexically collapsed.
  if raw_path.start_with?("/")
    uncollapsed = strip_os_root_symlink(raw_path)
  else
    uncollapsed = File.join(strip_os_root_symlink(Dir.pwd), raw_path)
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
      fail_guard("Refusing symlink component in #{label}: #{current}") if stat.symlink?
    rescue Errno::ENOENT
      # Remaining non-existent components cannot be symlinks; continue stepping in
      # case a later ".." steps back into an existing symlinked ancestor.
      next
    rescue Errno::EACCES => e
      fail_guard("Cannot inspect #{label} component #{current}: #{e.message}")
    end
  end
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
  tail.empty? ? base : File.join(base, *tail)
end

def path_within?(candidate, directory)
  candidate == directory || candidate.start_with?("#{directory}/")
end

def validate_cluster_name(cluster)
  unless cluster.is_a?(String) && cluster.match?(/\Ak9k-[a-z0-9](?:[a-z0-9-]{0,58}[a-z0-9])?\z/)
    fail_guard("Refusing non-disposable cluster name '#{cluster}': must match k9k-[a-z0-9-]+.")
  end
end

def validate_env_overrides
  PROXY_ENV_VARS.each do |var|
    val = ENV[var]
    next if val.nil? || val.strip.empty?

    fail_guard("Refusing proxy override via #{var}; unset proxy environment variables for loopback disposable Kind operations.")
  end

  KUBE_OVERRIDE_ENV_VARS.each do |var|
    val = ENV[var]
    next if val.nil? || val.strip.empty?

    fail_guard("Refusing Kubernetes client override via #{var}; disposable Kind scripts must not inherit external cluster overrides.")
  end

  ENV.each do |key, val|
    next if val.nil? || val.strip.empty?
    next unless key.match?(/\AKUBECTL_/i)

    fail_guard("Refusing Kubernetes client override via #{key}; disposable Kind scripts must not inherit external cluster overrides.")
  end

  docker_host = ENV["DOCKER_HOST"]
  if docker_host && !docker_host.strip.empty? && !docker_host.strip.start_with?("unix://")
    fail_guard("Refusing non-local DOCKER_HOST; only local unix:// Docker sockets are permitted.")
  end
end

def check_yaml_ast_strict(node, label)
  case node
  when Psych::Nodes::Alias
    fail_guard("Refusing YAML alias in #{label} to prevent ambiguous structure.")
  when Psych::Nodes::Mapping
    seen = {}
    node.children.each_slice(2) do |k_node, v_node|
      if k_node.is_a?(Psych::Nodes::Scalar)
        key = k_node.value
        fail_guard("Refusing duplicate YAML key '#{key}' in #{label}.") if seen.key?(key)
        seen[key] = true
      end
      check_yaml_ast_strict(k_node, label)
      check_yaml_ast_strict(v_node, label)
    end
  when Psych::Nodes::Sequence, Psych::Nodes::Document, Psych::Nodes::Stream
    node.children.each { |child| check_yaml_ast_strict(child, label) }
  end
end

def parse_strict_single_yaml_mapping(path, label)
  content = File.read(path)
  begin
    stream = Psych.parse_stream(content)
  rescue StandardError
    fail_guard("#{label} YAML could not be parsed (syntax error).")
  end
  unless stream.is_a?(Psych::Nodes::Stream) && stream.children.length == 1
    fail_guard("#{label} must contain exactly one YAML document.")
  end
  check_yaml_ast_strict(stream, label)

  begin
    doc = YAML.safe_load(content)
  rescue StandardError
    fail_guard("#{label} YAML could not be safely loaded.")
  end
  fail_guard("#{label} must be a YAML mapping.") unless doc.is_a?(Hash)
  doc
end

def assert_regular_file(path, label)
  reject_symlinks_in_path(path, label)
  begin
    stat = File.lstat(path)
  rescue Errno::ENOENT
    fail_guard("Missing file for #{label}: #{path}")
  end
  fail_guard("#{label} must be a regular non-symlink file: #{path}") unless stat.file?
end

def cmd_regular_file(args)
  fail_guard("usage: kind-guard.rb regular-file <path> <label>") unless args.length == 2
  assert_regular_file(args[0], args[1])
end

def cmd_paths(args)
  fail_guard("usage: kind-guard.rb paths <root> <cluster> <dir> <kubeconfig> <personas_kubeconfig>") unless args.length == 5

  root, cluster, kind_dir, kubeconfig, personas = args
  validate_cluster_name(cluster)
  validate_env_overrides

  reject_symlinks_in_path(kind_dir, "K9K_KIND_DIR")
  reject_symlinks_in_path(kubeconfig, "K9K_KIND_KUBECONFIG")
  reject_symlinks_in_path(personas, "K9K_KIND_PERSONAS_KUBECONFIG")

  if File.exist?(kind_dir) && !File.directory?(kind_dir)
    fail_guard("K9K_KIND_DIR exists and is not a directory: #{kind_dir}")
  end
  if File.exist?(kubeconfig)
    kc_stat = File.lstat(kubeconfig)
    fail_guard("K9K_KIND_KUBECONFIG exists and is not a regular file: #{kubeconfig}") unless kc_stat.file?
    fail_guard("Refusing hardlinked K9K_KIND_KUBECONFIG (nlink=#{kc_stat.nlink}): #{kubeconfig}") if kc_stat.nlink > 1
  end
  if File.exist?(personas)
    p_stat = File.lstat(personas)
    fail_guard("K9K_KIND_PERSONAS_KUBECONFIG exists and is not a regular file: #{personas}") unless p_stat.file?
    fail_guard("Refusing hardlinked K9K_KIND_PERSONAS_KUBECONFIG (nlink=#{p_stat.nlink}): #{personas}") if p_stat.nlink > 1
  end

  real_root = canonical_real_path(root)
  real_local_root = File.join(real_root, ".local")
  real_dir = canonical_real_path(kind_dir)
  real_kube = canonical_real_path(kubeconfig)
  real_personas = canonical_real_path(personas)

  forbidden_dirs = %w[/ /tmp /private/tmp /var /private/var /Users /Applications]
  if forbidden_dirs.include?(real_dir) || real_dir == real_root || real_dir == real_local_root
    fail_guard("Refusing unsafe K9K_KIND_DIR '#{real_dir}'.")
  end
  if path_within?(real_dir, real_root) && !path_within?(real_dir, real_local_root)
    fail_guard("K9K_KIND_DIR inside repository must live under .local/ (got '#{real_dir}').")
  end

  [
    ["K9K_KIND_KUBECONFIG", real_kube],
    ["K9K_KIND_PERSONAS_KUBECONFIG", real_personas],
  ].each do |label, candidate|
    if candidate == real_dir || candidate == real_root || candidate == real_local_root
      fail_guard("Refusing unsafe #{label} path '#{candidate}'.")
    end
    if path_within?(candidate, real_root) && !path_within?(candidate, real_local_root)
      fail_guard("#{label} inside repository must live under .local/ (got '#{candidate}').")
    end
  end

  fail_guard("K9K_KIND_KUBECONFIG and K9K_KIND_PERSONAS_KUBECONFIG must be distinct files.") if real_kube == real_personas

  home = ENV["HOME"]
  if home && !home.strip.empty?
    real_home = canonical_real_path(home)
    fail_guard("K9K_KIND_DIR must not be HOME itself.") if real_dir == real_home

    user_kube = File.join(home, ".kube")
    forbidden_kube_roots = [
      File.join(real_home, ".kube"),
      canonical_real_path(user_kube),
    ]
    if File.symlink?(user_kube)
      link_target = File.expand_path(File.readlink(user_kube), real_home)
      forbidden_kube_roots << canonical_real_path(link_target)
    end
    forbidden_kube_roots.uniq!

    [
      ["K9K_KIND_DIR", real_dir],
      ["K9K_KIND_KUBECONFIG", real_kube],
      ["K9K_KIND_PERSONAS_KUBECONFIG", real_personas],
    ].each do |label, candidate|
      forbidden_kube_roots.each do |kube_root|
        if path_within?(candidate, kube_root)
          fail_guard("Refusing #{label} inside user HOME/.kube (#{candidate}).")
        end
      end
    end
  end

  # Reject aliasing any entry in the caller's KUBECONFIG when it points outside K9K_KIND_DIR.
  caller_kc = ENV["KUBECONFIG"]
  if caller_kc && !caller_kc.strip.empty?
    caller_kc.split(":").each do |entry|
      next if entry.strip.empty?

      real_entry = canonical_real_path(entry)
      next if path_within?(real_entry, real_dir)

      if real_entry == real_kube || real_entry == real_personas
        fail_guard("Refusing disposable kubeconfig path aliasing external KUBECONFIG entry (#{real_entry}).")
      end
    end
  end
end

def cmd_kind_config(args)
  fail_guard("usage: kind-guard.rb kind-config <path> <expected_cluster>") unless args.length == 2

  path, expected_cluster = args
  validate_cluster_name(expected_cluster)
  validate_env_overrides
  assert_regular_file(path, "kind config")

  doc = parse_strict_single_yaml_mapping(path, "Kind config")
  api_version = doc["apiVersion"].to_s
  unless api_version.start_with?("kind.x-k8s.io/")
    fail_guard("Kind config apiVersion must start with kind.x-k8s.io/.")
  end
  fail_guard("Kind config must declare kind: Cluster.") unless doc["kind"] == "Cluster"
  if doc["name"] != expected_cluster
    fail_guard("Kind config name '#{doc['name']}' does not match disposable cluster '#{expected_cluster}'.")
  end

  networking = doc["networking"]
  if networking.is_a?(Hash) && networking.key?("apiServerAddress")
    addr = networking["apiServerAddress"].to_s.strip
    unless addr == "127.0.0.1" || addr == "::1"
      fail_guard("Kind config apiServerAddress '#{addr}' must be loopback (127.0.0.1 or ::1).")
    end
  end
end

def validate_loopback_server_url(server, cluster_name)
  unless server.is_a?(String) && !server.strip.empty?
    fail_guard("Cluster '#{cluster_name}' is missing a server URL.")
  end
  match = LOOPBACK_HTTPS_RE.match(server.strip)
  unless match
    fail_guard("Refusing non-loopback or non-HTTPS server endpoint for cluster '#{cluster_name}'; only explicit https://127.0.0.1:<port> or https://[::1]:<port> is allowed.")
  end
  port = match[1].to_i
  unless port >= 1 && port <= 65_535
    fail_guard("Cluster '#{cluster_name}' has an out-of-range loopback port.")
  end
end

def cmd_kubeconfig(args)
  fail_guard("usage: kind-guard.rb kubeconfig <admin|personas> <path> <expected_cluster>") unless args.length == 3

  mode, path, expected_cluster = args
  fail_guard("Unknown kubeconfig validation mode '#{mode}'.") unless %w[admin personas].include?(mode)
  validate_cluster_name(expected_cluster)
  validate_env_overrides
  assert_regular_file(path, "kubeconfig")
  kc_stat = File.lstat(path)
  fail_guard("Refusing hardlinked kubeconfig (nlink=#{kc_stat.nlink}): #{path}") if kc_stat.nlink > 1

  doc = parse_strict_single_yaml_mapping(path, "Kubeconfig")
  if doc.key?("kind") && doc["kind"] != "Config"
    fail_guard("Kubeconfig kind must be 'Config', got '#{doc['kind']}'.")
  end

  expected_context = "kind-#{expected_cluster}"
  current = doc["current-context"]
  unless current == expected_context
    fail_guard("Refusing kubeconfig current-context '#{current}'; expected disposable context '#{expected_context}'.")
  end

  # Validate clusters: must be exactly one cluster named expected_context on loopback HTTPS with inline CA and no proxy-url.
  clusters = doc["clusters"]
  fail_guard("Kubeconfig must define exactly one cluster entry.") unless clusters.is_a?(Array) && clusters.length == 1
  cluster_entry = clusters.first
  fail_guard("Malformed cluster entry in kubeconfig.") unless cluster_entry.is_a?(Hash)
  cluster_name = cluster_entry["name"]
  unless cluster_name == expected_context
    fail_guard("Refusing foreign cluster '#{cluster_name}'; expected '#{expected_context}'.")
  end
  cluster_spec = cluster_entry["cluster"]
  fail_guard("Missing cluster spec for '#{cluster_name}'.") unless cluster_spec.is_a?(Hash)
  FORBIDDEN_CLUSTER_KEYS.each do |forbidden|
    if cluster_spec.key?(forbidden) && !cluster_spec[forbidden].nil? && !cluster_spec[forbidden].to_s.strip.empty?
      fail_guard("Refusing cluster '#{forbidden}' override in kubeconfig for '#{cluster_name}'.")
    end
  end
  if cluster_spec["insecure-skip-tls-verify"] == true
    fail_guard("Refusing insecure-skip-tls-verify in kubeconfig for '#{cluster_name}'.")
  end
  ca_data = cluster_spec["certificate-authority-data"]
  unless ca_data.is_a?(String) && !ca_data.strip.empty?
    fail_guard("Cluster '#{cluster_name}' must provide inline certificate-authority-data.")
  end
  validate_loopback_server_url(cluster_spec["server"], cluster_name)

  # Validate users: no exec auth, no auth-provider, no impersonation, no external credential files, no basic auth.
  users = doc["users"]
  fail_guard("Kubeconfig users must be a list.") unless users.is_a?(Array)
  seen_users = {}
  users.each do |entry|
    fail_guard("Malformed user entry in kubeconfig.") unless entry.is_a?(Hash) && entry["name"].is_a?(String)
    uname = entry["name"]
    fail_guard("Ambiguous duplicate user '#{uname}' in kubeconfig.") if seen_users.key?(uname)

    uspec = entry["user"]
    fail_guard("Missing user spec for '#{uname}'.") unless uspec.is_a?(Hash)
    FORBIDDEN_USER_KEYS.each do |forbidden|
      if uspec.key?(forbidden) && !uspec[forbidden].nil?
        fail_guard("Refusing unsupported auth/credential field '#{forbidden}' on user '#{uname}'.")
      end
    end

    has_client_cert = uspec["client-certificate-data"].is_a?(String) && !uspec["client-certificate-data"].strip.empty? &&
                      uspec["client-key-data"].is_a?(String) && !uspec["client-key-data"].strip.empty?
    has_token = uspec["token"].is_a?(String) && !uspec["token"].strip.empty?
    unless has_client_cert || has_token
      fail_guard("User '#{uname}' must provide inline client certificate/key data or an inline token.")
    end
    seen_users[uname] = true
  end

  expected_users =
    if mode == "admin"
      [expected_context]
    else
      [expected_context, "k9k-ns-scoped", "k9k-logs-denied", "k9k-rollout-readonly"]
    end
  unless seen_users.keys.sort == expected_users.sort
    fail_guard("Kubeconfig users #{seen_users.keys.sort.inspect} do not match expected disposable #{mode} set #{expected_users.sort.inspect}.")
  end

  # Validate contexts: strict non-ambiguous set with expected cluster/user/namespace bindings.
  contexts = doc["contexts"]
  fail_guard("Kubeconfig contexts must be a list.") unless contexts.is_a?(Array)
  seen_contexts = {}
  contexts.each do |entry|
    fail_guard("Malformed context entry in kubeconfig.") unless entry.is_a?(Hash) && entry["name"].is_a?(String)
    cname = entry["name"]
    fail_guard("Ambiguous duplicate context '#{cname}' in kubeconfig.") if seen_contexts.key?(cname)
    cspec = entry["context"]
    fail_guard("Missing context spec for '#{cname}'.") unless cspec.is_a?(Hash)
    seen_contexts[cname] = cspec
  end

  if mode == "admin"
    unless seen_contexts.keys == [expected_context]
      fail_guard("Admin kubeconfig must contain only disposable context '#{expected_context}', got #{seen_contexts.keys.sort.inspect}.")
    end
    spec = seen_contexts[expected_context]
    unless spec["cluster"] == expected_context && spec["user"] == expected_context
      fail_guard("Admin context '#{expected_context}' has unexpected cluster/user references.")
    end
  else
    expected_bindings = {
      expected_context => { "cluster" => expected_context, "user" => expected_context, "namespace" => "k9k-fixtures" },
      "k9k-ns-scoped" => { "cluster" => expected_context, "user" => "k9k-ns-scoped", "namespace" => "k9k-fixtures" },
      "k9k-logs-denied" => { "cluster" => expected_context, "user" => "k9k-logs-denied", "namespace" => "k9k-fixtures" },
      "k9k-rollout-readonly" => { "cluster" => expected_context, "user" => "k9k-rollout-readonly", "namespace" => "k9k-fixtures" },
      "k9k-broken-ref" => { "cluster" => "missing-cluster", "user" => "missing-user", "namespace" => "k9k-fixtures" },
    }
    unless seen_contexts.keys.sort == expected_bindings.keys.sort
      fail_guard("Personas kubeconfig contexts #{seen_contexts.keys.sort.inspect} do not match expected disposable set #{expected_bindings.keys.sort.inspect}.")
    end
    expected_bindings.each do |cname, want|
      got = seen_contexts[cname]
      want.each do |field, expected_val|
        if got[field] != expected_val
          fail_guard("Persona context '#{cname}' field '#{field}' is '#{got[field]}', expected '#{expected_val}'.")
        end
      end
    end
  end
end

command = ARGV.shift
case command
when "paths"
  cmd_paths(ARGV)
when "regular-file"
  cmd_regular_file(ARGV)
when "kind-config"
  cmd_kind_config(ARGV)
when "kubeconfig"
  cmd_kubeconfig(ARGV)
else
  fail_guard("Unknown command '#{command}'. Expected: paths | regular-file | kind-config | kubeconfig")
end
