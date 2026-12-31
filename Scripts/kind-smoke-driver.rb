#!/usr/bin/ruby
# Sequential NDJSON request/response smoke driver for K9k's disposable Kind suite.
# Executes all 8 documented scenarios strictly one request at a time with
# monotonic request-id matching, per-request/stream timeouts, and zero secret output.

require "json"
require "yaml"
require "open3"
require "optparse"

SENSITIVE_USER_FIELDS = %w[token client-certificate-data client-key-data password].freeze
SENSITIVE_CLUSTER_FIELDS = %w[certificate-authority-data].freeze

class SmokeError < StandardError; end

def monotonic_now
  Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

def load_canaries(personas_path, decoy_path)
  secrets = []
  endpoints = []

  [personas_path, decoy_path].each do |path|
    next if path.nil? || !File.file?(path)

    begin
      doc = YAML.safe_load(File.read(path))
    rescue StandardError
      next
    end
    next unless doc.is_a?(Hash)

    Array(doc["clusters"]).each do |entry|
      spec = entry.is_a?(Hash) ? entry["cluster"] : nil
      next unless spec.is_a?(Hash)

      SENSITIVE_CLUSTER_FIELDS.each do |field|
        val = spec[field]
        secrets << val if val.is_a?(String) && val.length >= 8
      end
      srv = spec["server"]
      endpoints << srv if srv.is_a?(String) && srv.length >= 8
    end

    Array(doc["users"]).each do |entry|
      spec = entry.is_a?(Hash) ? entry["user"] : nil
      next unless spec.is_a?(Hash)

      SENSITIVE_USER_FIELDS.each do |field|
        val = spec[field]
        secrets << val if val.is_a?(String) && val.length >= 8
      end
    end

    if path == decoy_path
      Array(doc["contexts"]).each do |entry|
        cname = entry.is_a?(Hash) ? entry["name"] : nil
        secrets << cname if cname.is_a?(String) && cname.length >= 8
      end
    end
  end

  [secrets.uniq, endpoints.uniq]
end

class CoreSession
  def initialize(helper:, isolated_home:, initial_kubeconfig:, timeout:, secret_canaries:, endpoint_canaries:)
    @timeout = timeout
    @secret_canaries = secret_canaries
    @endpoint_canaries = endpoint_canaries
    @next_seq = 0
    @buffer = String.new(encoding: Encoding::BINARY)
    @stream_events = Hash.new { |h, k| h[k] = [] }
    @stderr_bytes = 0
    @stderr_lines = 0

    child_env = {
      "HOME" => isolated_home,
      "XDG_CONFIG_HOME" => File.join(isolated_home, ".config"),
      "KUBECONFIG" => initial_kubeconfig,
      "K9S_CONFIG_DIR" => nil,
      "HTTP_PROXY" => nil,
      "HTTPS_PROXY" => nil,
      "ALL_PROXY" => nil,
      "http_proxy" => nil,
      "https_proxy" => nil,
      "all_proxy" => nil,
      "KUBERNETES_MASTER" => nil,
      "KUBERNETES_SERVICE_HOST" => nil,
      "KUBERNETES_SERVICE_PORT" => nil,
    }
    ENV.keys.each do |key|
      child_env[key] = nil if key.match?(/\AKUBECTL_/i)
    end

    @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(child_env, helper, "serve")
    @stdin.sync = true
    @stderr_thread = Thread.new do
      begin
        while (chunk = @stderr.read(4096))
          @stderr_bytes += chunk.bytesize
          @stderr_lines += chunk.count("\n")
        end
      rescue IOError
        nil
      end
    end
  end

  def request(operation, params = nil, stream_id: nil, timeout: @timeout)
    @next_seq += 1
    req_id = "smoke-#{@next_seq}"
    payload = {
      "version" => 1,
      "id" => req_id,
      "operation" => operation,
    }
    payload["streamID"] = stream_id unless stream_id.nil?
    payload["params"] = params unless params.nil?

    begin
      @stdin.write("#{JSON.generate(payload)}\n")
      @stdin.flush
    rescue StandardError => e
      raise SmokeError, "Failed to write request '#{operation}' (#{req_id}): #{e.class}"
    end

    deadline = monotonic_now + timeout
    loop do
      env = read_envelope(deadline, "response for #{operation} (#{req_id})")
      if env["type"] == "response"
        unless env["id"] == req_id
          raise SmokeError, "Protocol mismatch on #{operation}: expected response id '#{req_id}', got '#{env['id']}'"
        end
        assert_no_secrets!(env, "#{operation} response", check_endpoints: false)
        return env
      end

      ev_stream = env["streamID"]
      if ev_stream.is_a?(String) && !ev_stream.empty?
        @stream_events[ev_stream] << env
      else
        raise SmokeError, "Unexpected non-response envelope type '#{env['type']}' while waiting for #{operation} (#{req_id})"
      end
    end
  end

  def request_ok(operation, params = nil, stream_id: nil, timeout: @timeout, check_endpoints: false)
    env = request(operation, params, stream_id: stream_id, timeout: timeout)
    if env["error"]
      err = env["error"]
      code = err.is_a?(Hash) ? err["code"] : "unknown"
      cat = (err.is_a?(Hash) && err["details"].is_a?(Hash)) ? err["details"]["category"] : nil
      detail = cat ? "#{code}/#{cat}" : code.to_s
      raise SmokeError, "#{operation} failed unexpectedly (error=#{detail})"
    end
    assert_no_secrets!(env, "#{operation} result", check_endpoints: check_endpoints)
    env["result"]
  end

  def request_error(operation, params = nil, stream_id: nil, timeout: @timeout)
    env = request(operation, params, stream_id: stream_id, timeout: timeout)
    unless env["error"].is_a?(Hash)
      raise SmokeError, "#{operation} unexpectedly succeeded; expected structured error"
    end
    assert_no_secrets!(env, "#{operation} error", check_endpoints: false)
    env["error"]
  end

  def collect_stream(stream_id, data_type:, error_type:, close_type:, timeout: @timeout)
    deadline = monotonic_now + timeout
    data_events = []
    error_events = []
    close_event = nil

    queue = @stream_events.delete(stream_id) || []
    while close_event.nil?
      env = queue.empty? ? read_envelope(deadline, "stream '#{stream_id}' (#{close_type})") : queue.shift
      if env["type"] == "response"
        raise SmokeError, "Unexpected response id '#{env['id']}' while reading stream '#{stream_id}'"
      end
      next unless env["streamID"] == stream_id

      assert_no_secrets!(env, "stream #{stream_id} event #{env['type']}", check_endpoints: false)
      case env["type"]
      when data_type
        data_events << env["result"]
      when error_type
        error_events << env["result"]
      when close_type
        close_event = env["result"]
      end
    end

    { data: data_events, errors: error_events, close: close_event }
  end

  def assert_no_secrets!(obj, label, check_endpoints: false)
    serialized = JSON.generate(obj)
    @secret_canaries.each do |secret|
      if serialized.include?(secret)
        raise SmokeError, "Secret leakage detected in #{label}!"
      end
    end
    if check_endpoints
      @endpoint_canaries.each do |endpoint|
        if serialized.include?(endpoint)
          raise SmokeError, "Cluster endpoint leakage detected in #{label}!"
        end
      end
    end
  end

  def close
    begin
      @stdin.close unless @stdin.closed?
    rescue IOError
      nil
    end
    unless @wait_thr.join(3)
      begin
        Process.kill("TERM", @wait_thr.pid)
      rescue Errno::ESRCH
        nil
      end
      unless @wait_thr.join(2)
        begin
          Process.kill("KILL", @wait_thr.pid)
        rescue Errno::ESRCH
          nil
        end
        @wait_thr.join(1)
      end
    end
    begin
      @stdout.close unless @stdout.closed?
    rescue IOError
      nil
    end
    begin
      @stderr.close unless @stderr.closed?
    rescue IOError
      nil
    end
    @stderr_thread.join(1) if @stderr_thread
  end

  private

  def read_envelope(deadline, context_label)
    line = read_line(deadline, context_label)
    begin
      env = JSON.parse(line)
    rescue JSON::ParserError
      raise SmokeError, "Malformed JSON envelope while waiting for #{context_label}"
    end
    unless env.is_a?(Hash) && env["version"] == 1 && env["type"].is_a?(String)
      raise SmokeError, "Invalid protocol envelope shape while waiting for #{context_label}"
    end
    env
  end

  def read_line(deadline, context_label)
    loop do
      newline_idx = @buffer.index("\n")
      if newline_idx
        raw = @buffer.slice!(0, newline_idx + 1)
        return raw.force_encoding(Encoding::UTF_8).sub(/\r?\n\z/, "")
      end

      remaining = deadline - monotonic_now
      if remaining <= 0
        raise SmokeError, "Timed out after #{@timeout}s waiting for #{context_label}"
      end

      ready = IO.select([@stdout], nil, nil, remaining)
      if ready.nil?
        raise SmokeError, "Timed out after #{@timeout}s waiting for #{context_label}"
      end

      begin
        chunk = @stdout.read_nonblock(65_536)
        @buffer << chunk
      rescue IO::WaitReadable
        next
      rescue EOFError
        raise SmokeError, "k9k-core closed stdout unexpectedly while waiting for #{context_label}"
      end
    end
  end
end

def assert_true(condition, message)
  raise SmokeError, message unless condition
end

def assert_forbidden(err, label, verb: nil, resource: nil, subresource: nil, group: nil)
  assert_true(err["code"] == "kubernetes_error", "#{label}: expected error.code=kubernetes_error, got '#{err['code']}'")
  details = err["details"]
  assert_true(details.is_a?(Hash), "#{label}: expected structured error.details")
  assert_true(details["category"] == "forbidden", "#{label}: expected details.category=forbidden, got '#{details['category']}'")
  if verb
    assert_true(details["verb"] == verb, "#{label}: expected details.verb=#{verb}, got '#{details['verb']}'")
  end
  if resource
    allowed_resources = resource.is_a?(Array) ? resource : [resource]
    assert_true(
      allowed_resources.include?(details["resource"]),
      "#{label}: expected details.resource in #{allowed_resources.inspect}, got '#{details['resource']}'"
    )
  end
  if subresource
    assert_true(details["subresource"] == subresource, "#{label}: expected details.subresource=#{subresource}, got '#{details['subresource']}'")
  end
  if group
    assert_true(details["group"] == group, "#{label}: expected details.group=#{group}, got '#{details['group']}'")
  end
end

def assert_rollout_history_ok(history, label)
  assert_true(history.is_a?(Hash), "#{label}: expected rollout.history object")
  assert_true(history["workloadKind"] == "Deployment", "#{label}: expected workloadKind=Deployment, got '#{history['workloadKind']}'")
  assert_true(history["workloadName"] == "web", "#{label}: expected workloadName=web, got '#{history['workloadName']}'")
  assert_true(history["namespace"] == "k9k-fixtures", "#{label}: expected namespace=k9k-fixtures, got '#{history['namespace']}'")
  revisions = history["revisions"]
  assert_true(revisions.is_a?(Array) && revisions.length >= 2, "#{label}: expected >= 2 rollout revisions, got #{revisions.is_a?(Array) ? revisions.length : 'non-array'}")
  all_replicasets = revisions.all? { |r| r.is_a?(Hash) && r["kind"] == "ReplicaSet" }
  assert_true(all_replicasets, "#{label}: expected all Deployment revisions to have kind=ReplicaSet")
  has_active = revisions.any? { |r| r.is_a?(Hash) && r["active"] == true }
  has_rollback_candidate = revisions.any? { |r| r.is_a?(Hash) && r["active"] == false && r["rollbackEligible"] == true }
  assert_true(has_active, "#{label}: expected at least one active revision")
  assert_true(has_rollback_candidate, "#{label}: expected at least one inactive rollback-eligible revision")
end

def assert_statefulset_rollout_history_ok(history, label)
  assert_true(history.is_a?(Hash), "#{label}: expected rollout.history object")
  assert_true(history["workloadKind"] == "StatefulSet", "#{label}: expected workloadKind=StatefulSet, got '#{history['workloadKind']}'")
  assert_true(history["workloadName"] == "database", "#{label}: expected workloadName=database, got '#{history['workloadName']}'")
  assert_true(history["namespace"] == "k9k-fixtures", "#{label}: expected namespace=k9k-fixtures, got '#{history['namespace']}'")
  revisions = history["revisions"]
  assert_true(revisions.is_a?(Array) && !revisions.empty?, "#{label}: expected >= 1 ControllerRevision entry, got #{revisions.is_a?(Array) ? revisions.length : 'non-array'}")
  all_controller_revisions = revisions.all? do |r|
    r.is_a?(Hash) &&
      r["kind"] == "ControllerRevision" &&
      !r["name"].to_s.empty? &&
      !r["uid"].to_s.empty? &&
      !r["revision"].to_s.empty? &&
      r["rollbackEligible"] == false
  end
  assert_true(all_controller_revisions, "#{label}: expected all revisions to be non-rollback-eligible ControllerRevision objects")
  has_active = revisions.any? do |r|
    r.is_a?(Hash) && r["active"] == true && %w[Current Updating].include?(r["status"])
  end
  assert_true(has_active, "#{label}: expected at least one active Current/Updating ControllerRevision")
end

def assert_effective_rbac_degraded_ok(analysis, label)
  assert_true(analysis.is_a?(Hash), "#{label}: expected rbac.effective object")
  subject = analysis["subject"]
  assert_true(subject.is_a?(Hash), "#{label}: expected subject object")
  assert_true(subject["kind"] == "ServiceAccount", "#{label}: expected subject.kind=ServiceAccount, got '#{subject['kind']}'")
  assert_true(subject["name"] == "fixture-reader", "#{label}: expected subject.name=fixture-reader, got '#{subject['name']}'")
  assert_true(subject["namespace"] == "k9k-fixtures", "#{label}: expected subject.namespace=k9k-fixtures, got '#{subject['namespace']}'")
  assert_true(analysis["truncated"] == false, "#{label}: expected truncated=false, got '#{analysis['truncated'].inspect}'")
  bindings = analysis["bindings"]
  assert_true(bindings.is_a?(Array) && bindings.empty?, "#{label}: expected empty bindings when RBAC listing is denied")
  warnings = analysis["warnings"]
  assert_true(warnings.is_a?(Array) && !warnings.empty?, "#{label}: expected non-empty warnings")
  assert_true(
    warnings.any? { |w| w.is_a?(String) && w.downcase.include?("static rbac explanation") },
    "#{label}: expected static RBAC disclaimer warning"
  )
  assert_true(
    warnings.any? { |w| w.is_a?(String) && w.include?("Permission denied listing RoleBindings") },
    "#{label}: expected RoleBindings list-denied warning"
  )
  assert_true(
    warnings.any? { |w| w.is_a?(String) && w.include?("Permission denied listing ClusterRoleBindings") },
    "#{label}: expected ClusterRoleBindings list-denied warning"
  )
end

def assert_effective_rbac_ok(analysis, label)
  assert_true(analysis.is_a?(Hash), "#{label}: expected rbac.effective object")
  subject = analysis["subject"]
  assert_true(subject.is_a?(Hash), "#{label}: expected subject object")
  assert_true(subject["kind"] == "ServiceAccount", "#{label}: expected subject.kind=ServiceAccount, got '#{subject['kind']}'")
  assert_true(subject["name"] == "fixture-reader", "#{label}: expected subject.name=fixture-reader, got '#{subject['name']}'")
  assert_true(subject["namespace"] == "k9k-fixtures", "#{label}: expected subject.namespace=k9k-fixtures, got '#{subject['namespace']}'")

  warnings = analysis["warnings"]
  assert_true(warnings.is_a?(Array) && !warnings.empty?, "#{label}: expected non-empty static disclaimer warnings")
  assert_true(
    warnings.any? { |w| w.is_a?(String) && w.downcase.include?("static rbac explanation") },
    "#{label}: expected static RBAC disclaimer warning"
  )
  assert_true(
    warnings.none? { |w| w.is_a?(String) && (w.include?("Could not list") || w.include?("Permission denied listing")) },
    "#{label}: unexpected binding list permission warning in admin context"
  )
  assert_true(analysis["truncated"] == false, "#{label}: expected truncated=false, got '#{analysis['truncated'].inspect}'")

  bindings = analysis["bindings"]
  assert_true(bindings.is_a?(Array) && !bindings.empty?, "#{label}: expected at least one RBAC binding for fixture-reader")
  binding = bindings.find do |b|
    b.is_a?(Hash) &&
      b["kind"] == "RoleBinding" &&
      b["name"] == "fixture-reader-can-read-config" &&
      b["namespace"] == "k9k-fixtures"
  end
  assert_true(!binding.nil?, "#{label}: missing RoleBinding/fixture-reader-can-read-config")
  assert_true(binding["roleKind"] == "Role", "#{label}: expected roleKind=Role, got '#{binding['roleKind']}'")
  assert_true(binding["roleName"] == "config-reader", "#{label}: expected roleName=config-reader, got '#{binding['roleName']}'")
  assert_true(binding["roleResolved"] == true, "#{label}: expected roleResolved=true")
  assert_true(binding["warning"].to_s.empty?, "#{label}: unexpected binding resolution warning '#{binding['warning']}'")

  rules = binding["rules"]
  assert_true(rules.is_a?(Array) && !rules.empty?, "#{label}: expected non-empty resolved rules for Role/config-reader")
  has_configmap_rule = rules.any? do |rule|
    next false unless rule.is_a?(Hash)

    api_groups = Array(rule["apiGroups"])
    resources = Array(rule["resources"])
    verbs = Array(rule["verbs"])
    api_groups.include?("") &&
      resources.include?("configmaps") &&
      (%w[get list watch] - verbs).empty?
  end
  assert_true(has_configmap_rule, "#{label}: expected resolved rule granting get/list/watch on core v1 configmaps")
end

def redact(text, canaries)
  out = text.to_s.dup
  canaries.each { |c| out.gsub!(c, "[REDACTED]") }
  out
end

options = { timeout: 20.0 }
OptionParser.new do |opts|
  opts.on("--helper PATH") { |v| options[:helper] = v }
  opts.on("--personas-kubeconfig PATH") { |v| options[:personas_kubeconfig] = v }
  opts.on("--missing-kubeconfig PATH") { |v| options[:missing_kubeconfig] = v }
  opts.on("--invalid-kubeconfig PATH") { |v| options[:invalid_kubeconfig] = v }
  opts.on("--isolated-home PATH") { |v| options[:isolated_home] = v }
  opts.on("--admin-context NAME") { |v| options[:admin_context] = v }
  opts.on("--timeout SECONDS", Float) { |v| options[:timeout] = v }
end.parse!(ARGV)

required_keys = %i[helper personas_kubeconfig missing_kubeconfig invalid_kubeconfig isolated_home admin_context]
required_keys.each do |key|
  if options[key].nil? || options[key].to_s.strip.empty?
    warn "kind-smoke-driver: missing required option --#{key.to_s.tr('_', '-')}"
    exit 1
  end
end
if options[:timeout] <= 0
  warn "kind-smoke-driver: --timeout must be positive"
  exit 1
end

decoy_kubeconfig = File.join(options[:isolated_home], ".kube", "config")
secret_canaries, endpoint_canaries = load_canaries(options[:personas_kubeconfig], decoy_kubeconfig)
all_canaries = (secret_canaries + endpoint_canaries).uniq
admin_context = options[:admin_context]

session = CoreSession.new(
  helper: options[:helper],
  isolated_home: options[:isolated_home],
  initial_kubeconfig: options[:missing_kubeconfig],
  timeout: options[:timeout],
  secret_canaries: secret_canaries,
  endpoint_canaries: endpoint_canaries
)

begin
  # Scenario 1: First-run missing kubeconfig (with decoy $HOME/.kube/config present)
  ping = session.request_ok("health.ping")
  assert_true(ping.is_a?(Hash) && ping["status"] == "ok" && ping["protocolVersion"] == 1, "Scenario 1: invalid health.ping response")

  missing_status = session.request_ok("kubeconfig.status", nil, check_endpoints: true)
  assert_true(missing_status["state"] == "missing", "Scenario 1: expected state=missing, got '#{missing_status['state']}'")
  assert_true(missing_status["contextCount"] == 0, "Scenario 1: expected contextCount=0, got #{missing_status['contextCount']}")
  missing_paths = Array(missing_status["paths"]).map { |p| p.is_a?(Hash) ? p["path"] : nil }
  assert_true(
    missing_paths.none? { |p| p && p.include?("/.kube/config") },
    "Scenario 1: kubeconfig.status unexpectedly fell back to ~/.kube/config"
  )
  missing_contexts = session.request_ok("context.list", nil, check_endpoints: true)
  assert_true(missing_contexts == [], "Scenario 1: expected empty context.list when kubeconfig is missing (no ~/.kube/config fallback)")
  puts "[1/8] PASS: First-run missing kubeconfig (isolated, zero ~/.kube/config fallback)"

  # Scenario 2: Malformed YAML kubeconfig diagnostics
  invalid_status = session.request_ok("kubeconfig.reload", { "path" => options[:invalid_kubeconfig] }, check_endpoints: true)
  assert_true(invalid_status["state"] == "invalid", "Scenario 2: expected state=invalid, got '#{invalid_status['state']}'")
  assert_true(invalid_status["contextCount"] == 0, "Scenario 2: expected contextCount=0 for invalid YAML")
  invalid_diags = Array(invalid_status["diagnostics"])
  assert_true(!invalid_diags.empty?, "Scenario 2: expected non-empty diagnostics for invalid YAML")
  puts "[2/8] PASS: Malformed YAML kubeconfig reports state=invalid with diagnostics"

  # Scenario 3: Enable Read-Only mode & reload to disposable personas kubeconfig
  ro = session.request_ok("policy.readOnly", { "enabled" => true })
  assert_true(ro.is_a?(Hash) && ro["enabled"] == true, "Scenario 3: policy.readOnly failed to enable")

  ready_status = session.request_ok("kubeconfig.reload", { "path" => options[:personas_kubeconfig] }, check_endpoints: true)
  assert_true(ready_status["state"] == "ready", "Scenario 3: expected state=ready, got '#{ready_status['state']}'")
  assert_true(ready_status["activeContext"] == admin_context, "Scenario 3: expected activeContext=#{admin_context}, got '#{ready_status['activeContext']}'")
  assert_true(ready_status["contextCount"] == 5, "Scenario 3: expected contextCount=5, got #{ready_status['contextCount']}")

  contexts = session.request_ok("context.list", nil, check_endpoints: true)
  context_names = Array(contexts).map { |c| c.is_a?(Hash) ? c["name"] : nil }.compact.sort
  expected_contexts = [admin_context, "k9k-ns-scoped", "k9k-logs-denied", "k9k-rollout-readonly", "k9k-broken-ref"].sort
  assert_true(context_names == expected_contexts, "Scenario 3: unexpected contexts #{context_names.inspect}")
  puts "[3/8] PASS: Read-only mode enabled and reloaded disposable personas kubeconfig (5 contexts, zero secret output)"

  # Scenario 4: Broken context diagnostics (k9k-broken-ref)
  broken = session.request_ok("context.inspect", { "name" => "k9k-broken-ref" }, check_endpoints: true)
  assert_true(broken.dig("cluster", "name") == "missing-cluster" && broken.dig("cluster", "exists") == false, "Scenario 4: expected missing cluster reference")
  assert_true(broken.dig("authInfo", "name") == "missing-user" && broken.dig("authInfo", "exists") == false, "Scenario 4: expected missing authInfo reference")
  diag_codes = Array(broken["diagnostics"]).map { |d| d.is_a?(Hash) ? d["code"] : nil }
  assert_true(diag_codes.include?("cluster_reference_missing"), "Scenario 4: missing cluster_reference_missing diagnostic")
  assert_true(diag_codes.include?("auth_reference_missing"), "Scenario 4: missing auth_reference_missing diagnostic")
  puts "[4/8] PASS: k9k-broken-ref reports cluster_reference_missing & auth_reference_missing without endpoint/secret leakage"

  # Scenario 5: k9k-ns-scoped (namespace/inspector/events/logs/rollout 403 recovery)
  sel_ns = session.request_ok("context.select", { "name" => "k9k-ns-scoped" })
  assert_true(sel_ns["selected"] == "k9k-ns-scoped", "Scenario 5: failed to select k9k-ns-scoped")

  err_ns_list = session.request_error("namespace.list")
  assert_forbidden(err_ns_list, "Scenario 5 namespace.list", verb: "list", resource: "namespaces")

  err_all_pods = session.request_error("resource.listPage", { "gvr" => "v1/pods", "namespaced" => true, "namespace" => "" })
  assert_forbidden(err_all_pods, "Scenario 5 cluster-wide pods", verb: "list", resource: "pods")

  ns_pods = session.request_ok("resource.listPage", { "gvr" => "v1/pods", "namespaced" => true, "namespace" => "k9k-fixtures" })
  pod_items = Array(ns_pods["items"])
  web_pods = pod_items.select { |item| item.is_a?(Hash) && item["name"].to_s.start_with?("web-") }
  assert_true(!web_pods.empty?, "Scenario 5: expected at least one web-* Pod in k9k-fixtures")
  web_pod = web_pods.find { |item| item["status"].to_s.downcase == "running" } || web_pods.first
  web_pod_name = web_pod["name"].to_s
  web_pod_uid = web_pod["uid"].to_s
  assert_true(!web_pod_name.empty? && !web_pod_uid.empty?, "Scenario 5: selected web Pod missing name or uid")

  ns_deploys = session.request_ok("resource.listPage", { "gvr" => "apps/v1/deployments", "namespaced" => true, "namespace" => "k9k-fixtures" })
  web_deploy = Array(ns_deploys["items"]).find { |item| item.is_a?(Hash) && item["name"] == "web" }
  assert_true(web_deploy && !web_deploy["uid"].to_s.empty?, "Scenario 5: expected Deployment/web with uid in k9k-fixtures")
  web_deploy_uid = web_deploy["uid"].to_s

  err_pod_get = session.request_error("resource.get", { "gvr" => "v1/pods", "namespaced" => true, "namespace" => "k9k-fixtures", "name" => web_pod_name })
  assert_forbidden(err_pod_get, "Scenario 5 inspector resource.get", verb: "get", resource: "pods")

  err_events = session.request_error("resource.events", { "namespace" => "k9k-fixtures", "uid" => web_pod_uid })
  assert_forbidden(err_events, "Scenario 5 inspector resource.events", verb: "list", resource: "events")

  err_ns_logs = session.request_error(
    "logs.open",
    { "namespace" => "k9k-fixtures", "pod" => web_pod_name, "follow" => false, "tailLines" => 20 },
    stream_id: "smoke-ns-logs"
  )
  assert_forbidden(err_ns_logs, "Scenario 5 logs.open", verb: "get", resource: "pods", subresource: "log")

  err_ns_rollout = session.request_error(
    "rollout.history",
    { "group" => "apps", "version" => "v1", "resource" => "deployments", "namespace" => "k9k-fixtures", "name" => "web", "expectedUID" => web_deploy_uid }
  )
  assert_forbidden(err_ns_rollout, "Scenario 5 rollout.history", group: "apps", resource: %w[deployments replicasets])

  err_ns_sts_rollout = session.request_error(
    "rollout.history",
    {
      "group" => "apps",
      "version" => "v1",
      "resource" => "statefulsets",
      "namespace" => "k9k-fixtures",
      "name" => "database",
      "expectedUID" => "00000000-0000-0000-0000-000000000000",
    }
  )
  assert_forbidden(err_ns_sts_rollout, "Scenario 5 StatefulSet rollout.history", verb: "get", group: "apps", resource: %w[statefulsets controllerrevisions])
  puts "[5/8] PASS: k9k-ns-scoped lists k9k-fixtures workloads and returns structured forbidden errors for cluster/inspector/events/logs/rollout"

  # Scenario 6: k9k-logs-denied (inspector get/events + rollout.history success, pods/log 403 recovery)
  sel_logs_denied = session.request_ok("context.select", { "name" => "k9k-logs-denied" })
  assert_true(sel_logs_denied["selected"] == "k9k-logs-denied", "Scenario 6: failed to select k9k-logs-denied")

  pod_obj = session.request_ok("resource.get", { "gvr" => "v1/pods", "namespaced" => true, "namespace" => "k9k-fixtures", "name" => web_pod_name })
  assert_true(pod_obj.is_a?(Hash) && pod_obj.dig("metadata", "name") == web_pod_name, "Scenario 6: resource.get returned wrong Pod")
  assert_true(pod_obj.dig("metadata", "namespace") == "k9k-fixtures", "Scenario 6: resource.get returned wrong namespace")
  containers = pod_obj.dig("spec", "containers")
  assert_true(containers.is_a?(Array) && !containers.empty?, "Scenario 6: resource.get Pod missing spec.containers")
  container_name = containers.first.is_a?(Hash) ? containers.first["name"].to_s : ""
  assert_true(!container_name.empty?, "Scenario 6: resource.get container missing name")

  pod_events = session.request_ok("resource.events", { "namespace" => "k9k-fixtures", "uid" => web_pod_uid })
  assert_true(pod_events.is_a?(Array), "Scenario 6: resource.events did not return an array")

  rollout_denied_ctx = session.request_ok(
    "rollout.history",
    { "group" => "apps", "version" => "v1", "resource" => "deployments", "namespace" => "k9k-fixtures", "name" => "web", "expectedUID" => web_deploy_uid }
  )
  assert_rollout_history_ok(rollout_denied_ctx, "Scenario 6 rollout.history")

  err_logs_denied = session.request_error(
    "logs.open",
    { "namespace" => "k9k-fixtures", "pod" => web_pod_name, "container" => container_name, "follow" => false, "tailLines" => 20 },
    stream_id: "smoke-logs-denied"
  )
  assert_forbidden(err_logs_denied, "Scenario 6 logs.open", verb: "get", resource: "pods", subresource: "log")
  puts "[6/8] PASS: k9k-logs-denied inspector get/events/rollout succeed and pods/log returns structured forbidden recovery"

  # Scenario 7: k9k-rollout-readonly (actual pod logs stream, rollout.history, rollback RBAC update denial)
  sel_rollout = session.request_ok("context.select", { "name" => "k9k-rollout-readonly" })
  assert_true(sel_rollout["selected"] == "k9k-rollout-readonly", "Scenario 7: failed to select k9k-rollout-readonly")

  logs_start = session.request_ok(
    "logs.open",
    { "namespace" => "k9k-fixtures", "pod" => web_pod_name, "container" => container_name, "follow" => false, "tailLines" => 100 },
    stream_id: "smoke-web-logs"
  )
  assert_true(logs_start.is_a?(Hash) && logs_start["status"] == "started" && logs_start["streamID"] == "smoke-web-logs", "Scenario 7: logs.open did not start stream")
  log_stream = session.collect_stream("smoke-web-logs", data_type: "logs.data", error_type: "logs.error", close_type: "logs.closed")
  assert_true(log_stream[:errors].empty?, "Scenario 7: logs stream emitted logs.error")
  assert_true(log_stream[:close].is_a?(Hash) && log_stream[:close]["reason"] == "completed", "Scenario 7: expected logs.closed reason=completed, got '#{log_stream[:close].inspect}'")
  non_empty_lines = log_stream[:data].count { |entry| entry.is_a?(Hash) && !entry["line"].to_s.strip.empty? }
  assert_true(non_empty_lines >= 1, "Scenario 7: expected at least 1 non-empty pod log line")

  rollout_ro = session.request_ok(
    "rollout.history",
    { "group" => "apps", "version" => "v1", "resource" => "deployments", "namespace" => "k9k-fixtures", "name" => "web", "expectedUID" => web_deploy_uid },
    check_endpoints: true
  )
  assert_rollout_history_ok(rollout_ro, "Scenario 7 rollout.history")

  ns_statefulsets = session.request_ok(
    "resource.listPage",
    { "gvr" => "apps/v1/statefulsets", "namespaced" => true, "namespace" => "k9k-fixtures" }
  )
  database_sts = Array(ns_statefulsets["items"]).find { |item| item.is_a?(Hash) && item["name"] == "database" }
  assert_true(database_sts && !database_sts["uid"].to_s.empty?, "Scenario 7: expected StatefulSet/database with uid in k9k-fixtures")
  database_sts_uid = database_sts["uid"].to_s

  rollout_sts = session.request_ok(
    "rollout.history",
    { "group" => "apps", "version" => "v1", "resource" => "statefulsets", "namespace" => "k9k-fixtures", "name" => "database", "expectedUID" => database_sts_uid },
    check_endpoints: true
  )
  assert_statefulset_rollout_history_ok(rollout_sts, "Scenario 7 StatefulSet rollout.history")

  rbac_update = session.request_ok(
    "rbac.check",
    { "verb" => "update", "gvr" => "apps/v1/deployments", "namespace" => "k9k-fixtures", "name" => "web" }
  )
  assert_true(rbac_update.is_a?(Hash) && rbac_update["allowed"] == false, "Scenario 7: expected rbac.check deployments update allowed=false")

  rbac_logs = session.request_ok(
    "rbac.check",
    { "verb" => "get", "gvr" => "v1/pods", "subresource" => "log", "namespace" => "k9k-fixtures", "name" => web_pod_name }
  )
  assert_true(rbac_logs.is_a?(Hash) && rbac_logs["allowed"] == true, "Scenario 7: expected rbac.check pods/log get allowed=true")

  effective_rbac_ro = session.request_ok(
    "rbac.effective",
    { "subjectKind" => "ServiceAccount", "subjectName" => "fixture-reader", "subjectNamespace" => "k9k-fixtures" },
    check_endpoints: true
  )
  assert_effective_rbac_degraded_ok(effective_rbac_ro, "Scenario 7 rbac.effective")
  puts "[7/8] PASS: k9k-rollout-readonly streamed #{non_empty_lines} pod log line(s), loaded Deployment & StatefulSet rollout history, and verified RBAC checks"

  # Scenario 8: Admin context discovery, CRD listing, Effective RBAC & explicit read-only guards on NONEXISTENT targets
  sel_admin = session.request_ok("context.select", { "name" => admin_context })
  assert_true(sel_admin["selected"] == admin_context, "Scenario 8: failed to select #{admin_context}")

  namespaces = session.request_ok("namespace.list")
  assert_true(namespaces.is_a?(Array) && namespaces.include?("k9k-fixtures"), "Scenario 8: namespace.list missing k9k-fixtures")

  discovery = session.request_ok("discovery.list")
  has_widget_crd = Array(discovery).any? do |entry|
    entry.is_a?(Hash) && entry["group"] == "k9k.example.com" && entry["resource"] == "widgets"
  end
  assert_true(has_widget_crd, "Scenario 8: discovery.list missing k9k.example.com/widgets")

  widgets_page = session.request_ok("resource.listPage", { "gvr" => "k9k.example.com/v1alpha1/widgets", "namespaced" => true, "namespace" => "k9k-fixtures" })
  has_sample_widget = Array(widgets_page["items"]).any? { |item| item.is_a?(Hash) && item["name"] == "sample-widget" }
  assert_true(has_sample_widget, "Scenario 8: widgets resource.listPage missing sample-widget")

  effective_rbac = session.request_ok(
    "rbac.effective",
    { "subjectKind" => "ServiceAccount", "subjectName" => "fixture-reader", "subjectNamespace" => "k9k-fixtures" },
    check_endpoints: true
  )
  assert_effective_rbac_ok(effective_rbac, "Scenario 8 rbac.effective")

  err_effective_invalid = session.request_error(
    "rbac.effective",
    { "subjectKind" => "ServiceAccount", "subjectName" => "fixture-reader" }
  )
  assert_true(
    err_effective_invalid["code"] == "invalid_params",
    "Scenario 8: expected rbac.effective missing subjectNamespace to return invalid_params, got '#{err_effective_invalid['code']}'"
  )

  # Read-only guards strictly target NONEXISTENT sentinel objects (never real fixtures).
  ro_delete = session.request_error(
    "resource.delete",
    {
      "gvr" => "v1/configmaps",
      "namespaced" => true,
      "namespace" => "k9k-fixtures",
      "name" => "k9k-nonexistent-readonly-guard",
      "confirm" => true,
    }
  )
  assert_true(ro_delete["code"] == "read_only", "Scenario 8: expected resource.delete read_only guard, got '#{ro_delete['code']}'")

  ro_ctx_update = session.request_error(
    "context.update",
    {
      "name" => "k9k-nonexistent-readonly-guard",
      "namespace" => "k9k-fixtures",
      "confirm" => true,
    }
  )
  assert_true(ro_ctx_update["code"] == "read_only", "Scenario 8: expected context.update read_only guard, got '#{ro_ctx_update['code']}'")

  ro_rollback = session.request_error(
    "deployment.rollback",
    {
      "namespace" => "k9k-fixtures",
      "replicaSet" => "k9k-nonexistent-readonly-guard-rs",
      "expectedRSUID" => "00000000-0000-0000-0000-000000000000",
      "confirm" => true,
    }
  )
  assert_true(ro_rollback["code"] == "read_only", "Scenario 8: expected deployment.rollback read_only guard, got '#{ro_rollback['code']}'")
  puts "[8/8] PASS: #{admin_context} discovered Widget CRD, verified rbac.effective, and blocked mutations on nonexistent targets in Read-Only mode"

  puts "Disposable Kind smoke suite passed (8/8 scenarios)."
rescue SmokeError => e
  warn "kind-smoke-driver: FAIL: #{redact(e.message, all_canaries)}"
  exit 1
rescue StandardError => e
  warn "kind-smoke-driver: UNEXPECTED ERROR (#{e.class}): #{redact(e.message, all_canaries)}"
  exit 1
ensure
  session.close
end
