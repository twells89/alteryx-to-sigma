#!/usr/bin/env ruby
# frozen_string_literal: true
# Offline tests for lib/sigma_rest.rb's Sigma CLI route (a fake `sigma` on PATH).
#   ruby scripts/test/test_sigma_rest_auth.rb
# Each scenario runs in a fresh Ruby process because sigma_rest.rb reads ENV and
# keeps token state at load time.

require 'minitest/autorun'
require 'open3'
require 'tmpdir'
require 'fileutils'
require 'json'

class SigmaRestAuthTest < Minitest::Test
  HERE = File.expand_path(__dir__)
  LIB  = File.expand_path('../lib', HERE)
  FAKE = File.join(HERE, 'fake_sigma.sh')

  def setup
    @tmp = Dir.mktmpdir('sigma-rest-auth')
    @bin = File.join(@tmp, 'bin')
    @home = File.join(@tmp, 'home')
    FileUtils.mkdir_p([@bin, @home])
    FileUtils.cp(FAKE, File.join(@bin, 'sigma'))
    FileUtils.chmod(0o755, File.join(@bin, 'sigma'))
    @log = File.join(@tmp, 'sigma.log')
    @count = File.join(@tmp, 'count')
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  # Runs `script` under a clean env; returns [stdout, stderr, success?].
  def ruby(script, env_hash = {}, with_cli: true, **env)
    env = env_hash.merge(env)
    base = {
      'PATH' => (with_cli ? "#{@bin}#{File::PATH_SEPARATOR}" : '') + ENV['PATH'].to_s.split(File::PATH_SEPARATOR).reject { |d| File.exist?(File.join(d, 'sigma')) }.join(File::PATH_SEPARATOR),
      'HOME' => @home,
      'FAKE_SIGMA_LOG' => @log,
      'FAKE_SIGMA_COUNT' => @count,
      'LANG' => 'en_US.UTF-8'
    }
    out, err, st = Open3.capture3(base.merge(env), RbConfig.ruby, '-I', LIB, '-r', 'sigma_rest', '-e', script, unsetenv_others: true)
    [out, err, st.success?]
  end

  def calls
    File.exist?(@log) ? File.read(@log).lines.map(&:strip) : []
  end

  def test_cli_only_user_needs_no_env_at_all
    out, err, ok = ruby("puts Sigma.base_url; puts Sigma.auth_token; puts ENV['SIGMA_AUTH_METHOD']; puts ENV['SIGMA_TOKEN_MINTED_AT'].inspect")
    assert ok, err
    assert_equal ['https://aws-api.sigmacomputing.com', 'aaa.bbb.tok1', 'sigma-cli', 'nil'], out.lines.map(&:strip)
    refute(calls.any? { |c| c.include?('login') }, 'must never run `sigma auth login`')
  end

  def test_token_is_reused_until_a_401
    out, err, ok = ruby("a = Sigma.auth_token; b = Sigma.auth_token; puts a, b")
    assert ok, err
    assert_equal %w[aaa.bbb.tok1 aaa.bbb.tok1], out.lines.map(&:strip)
    assert_equal 1, calls.count { |c| c.start_with?('auth token') }
  end

  def test_401_remints_once_through_the_cli_and_retries
    script = <<~RUBY
      require 'net/http'
      class FakeHttp
        attr_reader :seen
        def initialize; @seen = []; end
        def request(req)
          @seen << req['Authorization']
          res = (@seen.size == 1 ? Net::HTTPUnauthorized.new('1.1', '401', 'Unauthorized') : Net::HTTPOK.new('1.1', '200', 'OK'))
          res.instance_variable_set(:@read, true)
          res.instance_variable_set(:@body, @seen.size == 1 ? '{"code":"unauthorized"}' : '{"ok":true}')
          res
        end
      end
      h = FakeHttp.new
      r = Sigma.request(:get, '/v2/whoami', http: h)
      puts r.inspect, h.seen.inspect
    RUBY
    out, err, ok = ruby(script)
    assert ok, err
    assert_equal '{"ok" => true}', out.lines.first.strip.sub('{"ok"=>true}', '{"ok" => true}')
    assert_includes out, '["Bearer aaa.bbb.tok1", "Bearer aaa.bbb.tok2"]'
  end

  def test_second_401_is_surfaced_not_looped
    script = <<~RUBY
      require 'net/http'
      http = Object.new
      def http.request(_req)
        res = Net::HTTPUnauthorized.new('1.1', '401', 'Unauthorized')
        res.instance_variable_set(:@read, true); res.instance_variable_set(:@body, 'nope'); res
      end
      begin
        Sigma.request(:get, '/v2/whoami', http: http)
      rescue Sigma::Error => e
        puts 'raised: ' + e.message.lines.first
      end
    RUBY
    out, err, ok = ruby(script)
    assert ok, err
    assert_match(/raised: GET \/v2\/whoami -> 401/, out)
    assert_equal 2, calls.count { |c| c.start_with?('auth token') }, 'exactly one re-mint'
  end

  def test_explicit_base_url_must_match_the_profile_host
    _out, err, ok = ruby('Sigma.auth_token', 'SIGMA_BASE_URL' => 'https://api.eu.aws.sigmacomputing.com', 'SIGMA_AUTH_MODE' => 'sigma-cli')
    refute ok
    assert_match(/differs from SIGMA_BASE_URL/, err)
  end

  def test_auth_json_with_cli_method_has_no_known_age
    wd = File.join(@tmp, 'wd')
    FileUtils.mkdir_p(wd)
    path = File.join(wd, 'auth.json')
    File.write(path, JSON.generate('SIGMA_API_TOKEN' => 'aaa.bbb.old', 'SIGMA_BASE_URL' => 'https://aws-api.sigmacomputing.com', 'SIGMA_AUTH_METHOD' => 'sigma-cli'))
    old = Time.now - 3 * 3600
    File.utime(old, old, path) # an mtime-aged client-credential token would be stale by now
    out, err, ok = ruby("puts Sigma.token_stale?; puts Sigma.auth_token; puts ENV['SIGMA_AUTH_METHOD']", 'SIGMA_WORKDIR' => wd)
    assert ok, err
    assert_equal %w[false aaa.bbb.old sigma-cli], out.lines.map(&:strip)
    assert_empty calls.select { |c| c.start_with?('auth token') }
  end

  def test_auth_json_without_method_is_still_aged_by_mtime
    wd = File.join(@tmp, 'wd')
    FileUtils.mkdir_p(wd)
    path = File.join(wd, 'auth.json')
    File.write(path, JSON.generate('SIGMA_API_TOKEN' => 'aaa.bbb.old', 'SIGMA_BASE_URL' => 'https://aws-api.sigmacomputing.com'))
    old = Time.now - 3 * 3600
    File.utime(old, old, path)
    out, err, ok = ruby('puts Sigma.token_stale?', 'SIGMA_WORKDIR' => wd)
    assert ok, err
    assert_equal 'true', out.strip
  end

  def test_client_credentials_mode_ignores_the_cli
    out, _err, ok = ruby('puts Sigma.use_cli_provider?; puts Sigma.refreshable?', 'SIGMA_AUTH_MODE' => 'client-credentials')
    assert ok
    assert_equal %w[false false], out.lines.map(&:strip)
    assert_empty calls
  end

  def test_existing_client_credential_user_without_a_cli_is_unchanged
    env = { 'SIGMA_BASE_URL' => 'https://aws-api.sigmacomputing.com', 'SIGMA_CLIENT_ID' => 'id', 'SIGMA_CLIENT_SECRET' => 'secret' }
    out, err, ok = ruby('puts Sigma.use_cli_provider?; puts Sigma.refreshable?', env, with_cli: false)
    assert ok, err
    assert_equal %w[false true], out.lines.map(&:strip)
  end

  def test_client_credentials_do_not_require_python_when_cli_is_on_path
    env = { 'PATH' => @bin, 'SIGMA_BASE_URL' => 'https://aws-api.sigmacomputing.com', 'SIGMA_CLIENT_ID' => 'id', 'SIGMA_CLIENT_SECRET' => 'secret' }
    out, err, ok = ruby('puts Sigma.use_cli_provider?; puts Sigma.refreshable?', env)
    assert ok, err
    assert_equal %w[false true], out.lines.map(&:strip)
  end

  def test_bearer_only_env_token_with_no_refresh_source_is_not_refreshable
    out, err, ok = ruby('puts Sigma.refreshable?', { 'SIGMA_API_TOKEN' => 'aaa.bbb.ccc', 'SIGMA_BASE_URL' => 'https://aws-api.sigmacomputing.com' }, with_cli: false)
    assert ok, err
    assert_equal 'false', out.strip
  end

  def test_signed_out_cli_with_no_credentials_raises_an_actionable_error
    _out, err, ok = ruby('Sigma.auth_token', 'FAKE_SIGMA_AUTH' => 'FAILED (not logged in)')
    refute ok
    assert_match(/sigma auth login|credentials not set|SIGMA_CLIENT_ID not set|SIGMA_BASE_URL not set/, err)
  end
end
