# Sigma REST API wrapper with automatic 401 retry + token refresh.
#
# Sigma OAuth bearer tokens expire after ~1 hour. Long-running scripts (a
# 30-min conversion, an hour+ batch orchestration, an assessment readout)
# routinely outlive a single token and would otherwise fail mid-run.
#
# This module mirrors the shape of `tableau_rest.rb`. It provides:
#   - `Sigma.refresh_token!`         — re-do client_credentials exchange,
#                                       update in-memory token under a mutex
#   - `Sigma.auth_token`             — age-aware: re-mints automatically when
#                                       the token is older than TOKEN_TTL_SECONDS
#   - `Sigma.request(method, path)`  — catches 401, refreshes once, retries
#
# Token-freshness semantics (field lesson: sessions repeatedly hit 401s at
# ~+25min-past-expiry because `auth_token` kept returning the stale env token):
#   - A token minted by THIS process carries an in-memory minted_at stamp; when
#     it ages past TOKEN_TTL_SECONDS (50 min), auth_token re-mints proactively.
#   - The mint time is also surfaced as SIGMA_TOKEN_MINTED_AT (iso8601) so
#     child processes inherit the token's AGE along with the token itself.
#   - A token loaded from <WORK>/auth.json is aged by the file's mtime
#     (get_token.py writes it at mint time, so mtime == mint time).
#   - A bare env SIGMA_API_TOKEN with no known age is honored as-is
#     (age-unknown) — the request helper's 401 handler re-mints ONCE and
#     retries, then fails loudly.
#
# Auth sources (SIGMA_AUTH_MODE = auto (default) | sigma-cli | client-credentials):
#   - Sigma CLI: a signed-in `sigma` profile (`sigma auth login`, interactive,
#     run by a human once). Tokens come from scripts/get_token.py, which runs
#     `sigma auth token`. SIGMA_BASE_URL is optional on this route (the profile
#     supplies the host); SIGMA_CLI_PROFILE picks a profile. CLI tokens carry no
#     known age, so a 401 triggers exactly one re-mint through the CLI.
#   - Client credentials: SIGMA_BASE_URL, SIGMA_CLIENT_ID, SIGMA_CLIENT_SECRET
#     (minted in-process; used whenever the Sigma CLI is absent or the mode says so).
# In auto mode the Sigma CLI is tried first when `sigma` is on PATH, then client
# credentials. Once a token is minted its method is remembered in
# SIGMA_AUTH_METHOD so a refresh never silently switches identity.
# Optional env: SIGMA_API_TOKEN (initial token; refreshed on demand).
#
# Usage:
#   require_relative 'lib/sigma_rest'
#   wb = Sigma.request(:get, "/v2/workbooks/#{id}")
#   Sigma.request(:post, '/v2/workbooks', body: { name: n, folderId: f, contents: doc }.to_json)
#
# All methods return parsed Hash/Array (or raw bytes for binary endpoints).

require 'net/http'
require 'uri'
require 'json'
require 'base64'
require 'open3'
require 'time'

# Agent-neutral credential bootstrap. Claude Code injects creds from
# ~/.claude/settings.json into the env automatically; other agents (Cursor,
# Cortex Code, plain shell) don't. If the Sigma creds aren't in ENV yet, load
# them from the neutral cred file written by setup.rb. Existing env always wins.
_neutral_env = File.expand_path('~/.sigma-migration/env')
if ENV['SIGMA_CLIENT_ID'].nil? && File.exist?(_neutral_env)
  File.foreach(_neutral_env, encoding: 'UTF-8') do |line|
    next unless (m = line.chomp.match(/\A\s*(?:export\s+)?([A-Z_][A-Z0-9_]*)=(.*)\z/))
    key, raw = m[1], m[2].strip
    raw = raw[1..-2] if raw.length >= 2 &&
      ((raw.start_with?("'") && raw.end_with?("'")) || (raw.start_with?('"') && raw.end_with?('"')))
    # A SIGMA_CLI_PROFILE copied from the file is a default, not a caller's
    # explicit choice; tell the token provider so it does not pin the org.
    ENV['SIGMA_CLI_PROFILE_FROM_FILE'] = raw if key == 'SIGMA_CLI_PROFILE' && ENV[key].nil?
    ENV[key] ||= raw
  end
end

# File-based token handoff (shell-neutral, kills the `eval "$(get-token.sh)"`
# bash idiom that PowerShell/cmd cannot run). scripts/get_token.py writes
# <WORK>/auth.json = {"SIGMA_API_TOKEN": ..., "SIGMA_BASE_URL": ...}. Read it
# here so any shell/agent can mint once (python) and every downstream Ruby
# script picks the token up. Precedence: explicit env ALWAYS wins → auth.json →
# (later) client-credential self-mint via refresh_token!. auth.json is
# .gitignored and holds a live bearer token — never print it.
if ENV['SIGMA_API_TOKEN'].nil?
  _auth_candidates = [ENV['SIGMA_WORKDIR'], Dir.pwd].compact
                        .map { |d| File.join(d, 'auth.json') }
  _auth_path = _auth_candidates.find { |p| File.exist?(p) }
  if _auth_path
    begin
      _auth = JSON.parse(File.read(_auth_path, encoding: 'bom|utf-8'))
      if _auth['SIGMA_API_TOKEN']
        ENV['SIGMA_API_TOKEN'] ||= _auth['SIGMA_API_TOKEN']
        ENV['SIGMA_AUTH_METHOD'] ||= _auth['SIGMA_AUTH_METHOD'] if _auth['SIGMA_AUTH_METHOD']
        # get_token.py writes auth.json at mint time, so SIGMA_TOKEN_MINTED_AT
        # (or, for older files, the file's mtime) IS the token's mint time —
        # record it so auth_token can age the token out proactively instead of
        # discovering staleness via a mid-phase 401. A Sigma CLI token has no
        # known mint time (the CLI owns its lifetime), so it stays age-unknown.
        if _auth['SIGMA_AUTH_METHOD'] != 'sigma-cli'
          ENV['SIGMA_TOKEN_MINTED_AT'] ||= (_auth['SIGMA_TOKEN_MINTED_AT'] || File.mtime(_auth_path).utc.iso8601)
        end
      end
      ENV['SIGMA_BASE_URL'] ||= _auth['SIGMA_BASE_URL'] if _auth['SIGMA_BASE_URL']
    rescue JSON::ParserError
      # A corrupt auth.json must not wedge the run — fall through to self-mint.
    end
  end
end

module Sigma
  class Error < StandardError; end
  class AuthError < Error; end

  # Sigma bearer tokens live ~60 minutes. Any token older than this is treated
  # as stale and re-minted proactively (50 min leaves a safety margin), so long
  # phases stop tripping over mid-run 401s from a token that quietly expired.
  TOKEN_TTL_SECONDS = 50 * 60

  @token_mutex = Mutex.new
  @token_override = nil
  @minted_at = nil
  @refresh_inflight = false

  module_function

  # The API host. With a Sigma CLI sign-in SIGMA_BASE_URL may be unset: the first
  # token mint then stores the profile's host (validated) in ENV.
  def base_url
    b = ENV['SIGMA_BASE_URL'].to_s
    if b.empty? && use_cli_provider?
      refresh_token!
      b = ENV['SIGMA_BASE_URL'].to_s
    end
    raise Error, 'SIGMA_BASE_URL not set (set it, or sign in with the Sigma CLI: sigma auth login)' if b.empty?
    b
  end

  # SIGMA_AUTH_MODE: auto (default), sigma-cli, or client-credentials.
  def auth_mode
    m = ENV['SIGMA_AUTH_MODE'].to_s.strip
    m.empty? ? 'auto' : m
  end

  def sigma_cli_on_path?
    ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? do |dir|
      %w[sigma sigma.exe].any? { |n| File.file?(File.join(dir, n)) && File.executable?(File.join(dir, n)) }
    end
  end

  # True when the next mint should go through scripts/get_token.py (Sigma CLI).
  #   sigma-cli           -> always
  #   client-credentials  -> never
  #   auto                -> when a CLI token is already in use, or when no method
  #                          is known yet and `sigma` is on PATH. A run that has
  #                          settled on client credentials stays there.
  def use_cli_provider?
    case auth_mode
    when 'client-credentials' then false
    when 'sigma-cli' then true
    else
      method = ENV['SIGMA_AUTH_METHOD']
      method == 'sigma-cli' ||
        (method != 'client-credentials' && sigma_cli_on_path? && !python_command.nil?)
    end
  end

  # Whether a 401 / stale token can be fixed by minting again.
  def refreshable?
    !ENV['SIGMA_CLIENT_ID'].to_s.empty? || use_cli_provider?
  end

  # Security (A2): only transmit Sigma credentials to an https://
  # sigmacomputing.com host. A poisoned SIGMA_BASE_URL would otherwise
  # exfiltrate the client id/secret. Opt out (self-hosted/dev) with
  # SIGMA_ALLOW_INSECURE_BASE_URL=1 (loud warning).
  def self.validate_base_url!(base)
    if ENV['SIGMA_ALLOW_INSECURE_BASE_URL'] == '1'
      warn "WARNING: SIGMA_ALLOW_INSECURE_BASE_URL=1 — skipping SIGMA_BASE_URL validation (#{base})"; return
    end
    u = (URI.parse(base) rescue nil); host = u&.host&.downcase
    abort "FATAL: SIGMA_BASE_URL must use https:// (got '#{base}') — refusing to send Sigma credentials." unless u&.scheme == 'https'
    abort "FATAL: SIGMA_BASE_URL host '#{host}' is not a sigmacomputing.com host — refusing to send Sigma credentials. Set SIGMA_ALLOW_INSECURE_BASE_URL=1 to override." unless host == 'sigmacomputing.com' || host&.end_with?('.sigmacomputing.com')
  end

  # Return a token that is safe to use RIGHT NOW.
  #   - No token anywhere → mint one.
  #   - Known mint time (this process minted it, a parent surfaced
  #     SIGMA_TOKEN_MINTED_AT, or auth.json's mtime) and age > TTL → re-mint
  #     (requires SIGMA_CLIENT_ID or a Sigma CLI sign-in; without either the
  #     stale token is returned and the 401 path surfaces the failure loudly).
  #   - Age unknown (bare env SIGMA_API_TOKEN) → honored as-is; the request
  #     helper's 401 handler re-mints once and retries.
  def auth_token
    tok = @token_mutex.synchronize { @token_override } || ENV['SIGMA_API_TOKEN']
    return refresh_token! if tok.nil? || tok.empty?
    return refresh_token! if token_stale? && refreshable?
    tok
  end

  # When the current token was minted, if known. The in-memory stamp (set by
  # refresh_token! in this process) wins; else SIGMA_TOKEN_MINTED_AT (iso8601,
  # set by a parent process's mint or by the auth.json bootstrap from mtime).
  # nil = age unknown.
  def token_minted_at
    m = @token_mutex.synchronize { @minted_at }
    return m if m
    ts = ENV['SIGMA_TOKEN_MINTED_AT'].to_s
    return nil if ts.empty?
    begin
      Time.parse(ts)
    rescue ArgumentError
      nil
    end
  end

  def token_stale?
    minted = token_minted_at
    !minted.nil? && (Time.now - minted) > TOKEN_TTL_SECONDS
  end

  # Mint a new token and store it — through the Sigma CLI (scripts/get_token.py)
  # or the OAuth client_credentials exchange, per `use_cli_provider?`.
  # Thread-safe and single-flight: concurrent callers all wait for one
  # exchange and share the result. Returns the new token.
  def refresh_token!
    @token_mutex.synchronize do
      return @token_override if @refresh_inflight
      @refresh_inflight = true
    end
    begin
      use_cli_provider? ? mint_via_cli_provider! : mint_via_client_credentials!
    ensure
      @token_mutex.synchronize { @refresh_inflight = false }
    end
  end

  def mint_via_client_credentials!
    cid    = ENV.fetch('SIGMA_CLIENT_ID')     { raise AuthError, 'SIGMA_CLIENT_ID not set' }
    secret = ENV.fetch('SIGMA_CLIENT_SECRET') { raise AuthError, 'SIGMA_CLIENT_SECRET not set' }
    base = ENV['SIGMA_BASE_URL'].to_s
    raise AuthError, 'SIGMA_BASE_URL not set' if base.empty?
    Sigma.validate_base_url!(base)
    creds = Base64.strict_encode64("#{cid}:#{secret}")
    uri = URI("#{base}/v2/auth/token")
    req = Net::HTTP::Post.new(uri)
    req['Authorization'] = "Basic #{creds}"
    req['Content-Type']  = 'application/x-www-form-urlencoded'
    req.body = 'grant_type=client_credentials'
    res = Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 30) { |h| h.request(req) }
    raise AuthError, "token exchange -> #{res.code} #{res.body}" unless res.is_a?(Net::HTTPSuccess)
    tok = JSON.parse(res.body)['access_token']
    raise AuthError, "token exchange returned no access_token: #{res.body}" if tok.nil? || tok.empty?
    now = Time.now
    @token_mutex.synchronize do
      @token_override = tok
      @minted_at = now
    end
    # Surface the refreshed token — and its mint time, so child processes
    # inherit the token's AGE and re-mint on schedule too — to child
    # processes / shell evals.
    ENV['SIGMA_API_TOKEN'] = tok
    ENV['SIGMA_TOKEN_MINTED_AT'] = now.utc.iso8601
    ENV['SIGMA_AUTH_METHOD'] = 'client-credentials'
    tok
  end

  # First usable Python launcher (python3 on POSIX; python / py -3 on Windows).
  def python_command
    [%w[python3], %w[python], %w[py -3]].find do |cmd|
      ENV.fetch('PATH', '').split(File::PATH_SEPARATOR).any? do |dir|
        %W[#{cmd[0]} #{cmd[0]}.exe].any? { |n| File.file?(File.join(dir, n)) && File.executable?(File.join(dir, n)) }
      end
    end
  end

  # Mint through scripts/get_token.py, the single implementation of the Sigma
  # CLI route (`sigma auth token`; it never runs the interactive `auth login`).
  # Once a CLI token is in use, later refreshes pin --auth-mode sigma-cli so they
  # can never fall through to a different identity.
  def mint_via_cli_provider!
    provider = File.expand_path('../get_token.py', __dir__)
    raise AuthError, "Sigma token provider not found: #{provider}" unless File.file?(provider)
    py = python_command or raise AuthError, 'Python 3 is required to mint a token from the Sigma CLI (scripts/get_token.py)'
    pin_cli = auth_mode == 'sigma-cli' || ENV['SIGMA_AUTH_METHOD'] == 'sigma-cli'
    out, err, status = Open3.capture3(*py, provider, '--print-export',
                                      '--auth-mode', pin_cli ? 'sigma-cli' : 'auto', stdin_data: '')
    unless status.success?
      detail = err.to_s.lines.map(&:strip).reject(&:empty?).last(3).join(' | ')
      raise AuthError, "Sigma token provider failed#{detail.empty? ? '' : ": #{detail}"}"
    end
    values = {}
    out.each_line do |line|
      if (m = line.chomp.match(/\Aexport (SIGMA_API_TOKEN|SIGMA_TOKEN_MINTED_AT|SIGMA_AUTH_METHOD|SIGMA_BASE_URL)=(.+)\z/))
        values[m[1]] = m[2].sub(/\A'(.*)'\z/, '\1')
      elsif line.chomp == 'unset SIGMA_TOKEN_MINTED_AT'
        values['SIGMA_TOKEN_MINTED_AT'] = nil
      end
    end
    tok = values['SIGMA_API_TOKEN']
    raise AuthError, 'Sigma token provider returned no token' if tok.nil? || tok !~ /\A[A-Za-z0-9._~+\/=-]+\z/
    method = values['SIGMA_AUTH_METHOD']
    raise AuthError, 'Sigma token provider omitted SIGMA_AUTH_METHOD' unless %w[sigma-cli client-credentials].include?(method)
    if (base = values['SIGMA_BASE_URL']) && ENV['SIGMA_BASE_URL'].to_s.empty?
      # The provider validated the profile's host; re-check before sending a bearer to it.
      Sigma.validate_base_url!(base)
      ENV['SIGMA_BASE_URL'] = base
    end
    minted = values['SIGMA_TOKEN_MINTED_AT'] && (Time.parse(values['SIGMA_TOKEN_MINTED_AT']) rescue nil)
    @token_mutex.synchronize do
      @token_override = tok
      @minted_at = minted
    end
    ENV['SIGMA_API_TOKEN'] = tok
    ENV['SIGMA_AUTH_METHOD'] = method
    if minted then ENV['SIGMA_TOKEN_MINTED_AT'] = minted.utc.iso8601 else ENV.delete('SIGMA_TOKEN_MINTED_AT') end
    tok
  end

  # Exhaustively read a paginated LIST endpoint: GET `path` with limit=1000
  # (the documented API maximum; the server default is 50) and follow
  # `nextPage` tokens until exhausted, returning the concatenated `entries`.
  # Unpaginated single-page responses reached END OF SUPPORT on 2026-06-02 —
  # a bare first-page GET now silently truncates at the default page size
  # (field case: a 599-column workbook whose error-column audit saw only the
  # first page). `path` may already carry a query string. The nextPage token
  # is opaque (URL-encoded on reuse); a repeated token or a non-Hash body ends
  # the loop defensively rather than spinning — and the repeated-token stop
  # names itself on stderr, because a silent defensive stop is invisible
  # truncation, the exact bug class this helper exists to remove.
  #
  # An optional block receives each page's parsed body as it arrives; callers
  # use it for page-level observability (e.g. announcing a multi-page fetch on
  # stderr) without re-implementing the loop.
  # Sigma's list endpoints use TWO different pagination conventions, and the
  # cursor field name and the query-param name must be matched as a PAIR:
  #   `nextPage`      -> send back as `page=`        (most /v2 list endpoints)
  #   `nextPageToken` -> send back as `pageToken=`   (e.g. the columns endpoint,
  #                                                   /v2/connections/tables/{inodeId}/columns)
  # Handling only the first convention is a SILENT TRUNCATION, not an error: the
  # second-convention endpoints simply never expose `nextPage`, so the loop ends
  # after page 1 and returns exactly the server's default page size (50) with no
  # warning. Measured live on a real 149-column table: 50 of 149 columns
  # returned, which surfaced downstream as 99 phantom "missing" columns in the
  # domo column pre-flight — and, far worse, would let assert-phase6-ran.rb's
  # error-column audit inspect only the first 50 columns of a wide table and
  # still report clean (bead 0h11; same class as bf1f, different endpoint).
  # Mixing the pair is its own trap: feeding a `nextPageToken` back as `page=`
  # makes the server re-serve page 1 forever, so the repeated-cursor guard below
  # is what keeps a half-fix from becoming an infinite loop.
  def list_entries(path, limit: 1000, http: nil)
    entries = []
    cursor = nil
    cursor_param = nil
    seen = {}
    pages = 0
    loop do
      qs = "limit=#{limit.to_i}"
      qs += "&#{cursor_param}=#{URI.encode_www_form_component(cursor)}" if cursor
      data = request(:get, "#{path}#{path.include?('?') ? '&' : '?'}#{qs}", http: http)
      break unless data.is_a?(Hash)
      pages += 1
      yield data if block_given?
      entries.concat(data['entries'] || [])

      # Read whichever cursor this endpoint actually returned, and remember the
      # param it must be sent back as.
      if !data['nextPage'].nil? && !data['nextPage'].to_s.empty?
        cursor = data['nextPage']
        cursor_param = 'page'
      elsif !data['nextPageToken'].nil? && !data['nextPageToken'].to_s.empty?
        cursor = data['nextPageToken']
        cursor_param = 'pageToken'
      else
        break
      end

      if seen[cursor]
        warn "#{path}: server repeated #{cursor_param} cursor #{cursor.inspect} — " \
             "stopping after #{pages} page(s) to avoid an infinite loop (list may be incomplete)"
        break
      end
      seen[cursor] = true
    end
    entries
  end

  def request(method, path, body: nil, content_type: 'application/json', accept: 'application/json', binary: false, http: nil)
    uri = URI("#{base_url}#{path}")
    attempts = 0
    loop do
      attempts += 1
      req = case method
            when :get    then Net::HTTP::Get.new(uri)
            when :post   then Net::HTTP::Post.new(uri)
            when :put    then Net::HTTP::Put.new(uri)
            when :patch  then Net::HTTP::Patch.new(uri)
            when :delete then Net::HTTP::Delete.new(uri)
            else raise ArgumentError, "unsupported method #{method}"
            end
      req['Authorization'] = "Bearer #{auth_token}"
      req['Accept']        = accept
      if body
        req['Content-Type'] = content_type
        req.body = body
      end

      res = if http
              http.request(req)
            else
              Net::HTTP.start(uri.host, uri.port, use_ssl: true, read_timeout: 120) { |h| h.request(req) }
            end

      # Sigma returns 401 with code:"unauthorized" when the bearer expires.
      # Refresh once and retry; on a second 401, surface the error.
      if res.code.to_i == 401 && attempts == 1 && refreshable?
        refresh_token!
        next
      end
      unless res.is_a?(Net::HTTPSuccess)
        raise Error, "#{method.upcase} #{path} -> #{res.code} #{res.message}\n#{res.body}"
      end
      return res.body if binary
      return res.body unless accept == 'application/json'
      return res.body.empty? ? nil : JSON.parse(res.body)
    end
  end
end
