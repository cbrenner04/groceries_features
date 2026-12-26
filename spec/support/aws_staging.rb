# frozen_string_literal: true

require "fileutils"
require "ipaddr"
require "json"
require "open3"
require "securerandom"
require "sequel"
require "shellwords"
require "socket"
require "time"
require "tmpdir"

module AwsStaging
  REPOSITORY = "cbrenner04/groceries-service"
  API_HOST = "api-staging.groceries-app.com"
  FRONTEND = "https://staging.groceries-app.com"
  SESSION = "GROCERIES_AWS_STAGING_SESSION"
  RUN_ID = /\A[1-9][0-9]{0,29}-[1-9][0-9]{0,8}\z/
  NONPUBLIC = %w[
    0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
    192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24
    203.0.113.0/24 224.0.0.0/3
  ].map { |network| IPAddr.new(network) }.freeze

  class Error < StandardError; end

  def self.command(*args, input: "")
    output, _error, status = Open3.capture3(*args, stdin_data: input)
    raise Error, "Staging command failed: #{args.first}. Check local access and staging status." unless status.success?

    output
  rescue Errno::ENOENT
    raise Error, "Install #{args.first} to use AWS staging."
  end

  def self.json(*args, input: "")
    JSON.parse(command(*args, input:))
  rescue JSON::ParserError
    raise Error, "Invalid staging response from #{args.first}.", cause: nil
  end

  def self.github(path = nil, *options, input: "")
    json("gh", "api", "--hostname", "github.com", ["repos/#{REPOSITORY}", path].compact.join("/"), *options, input:)
  end

  def self.lightsail(operation, *options)
    json("aws", "lightsail", operation, *options, "--region", "us-east-1", "--output", "json",
         "--no-cli-pager", "--cli-connect-timeout", "5", "--cli-read-timeout", "10")
  end

  def self.public_ipv4?(value)
    return false unless value.is_a?(String)

    ip = IPAddr.new(value)
    ip.ipv4? && ip.to_s == value && NONPUBLIC.none? { |network| network.include?(ip) }
  rescue IPAddr::InvalidAddressError
    false
  end

  def self.dns_address
    records = %w[A AAAA].flat_map do |type|
      command("dig", "+short", "+time=3", "+tries=2", "#{API_HOST}.", type).split
    end
    unless records.one? && public_ipv4?(records.first)
      raise Error, "No unambiguous AWS staging DNS address. Run AWS staging on master with interactive retention."
    end

    records.first
  end

  def self.database_name(run_id)
    raise Error, "Invalid AWS staging run identity." unless RUN_ID.match?(run_id)

    "groceries_staging_#{run_id.tr('-', '_')}"
  end

  # Identifies the Lightsail host, its successful GitHub attempt and the immutable release it serves.
  class Deployment
    attr_reader :name, :run_id, :ip, :connection

    def initialize(directory)
      @ip = AwsStaging.dns_address
      hosts = AwsStaging.lightsail("get-instances").fetch("instances").select { |host| host["publicIpAddress"] == ip }
      raise Error, "Staging DNS must identify exactly one Lightsail instance." unless hosts.one?

      @name = hosts.first.fetch("name")
      @run_id = name.delete_prefix("groceries-staging-")
      AwsStaging.database_name(run_id)
      @identity = identity(hosts.first)
      @branch = AwsStaging.github.fetch("default_branch")
      @directory = directory
      load_connection
    end

    def confirm
      raise Error, "Staging DNS changed during setup." unless AwsStaging.dns_address == ip

      host = AwsStaging.lightsail("get-instance", "--instance-name", name).fetch("instance")
      raise Error, "Staging host identity changed during setup." unless identity(host) == @identity

      host
    end

    def authorize
      operator_ip = AwsStaging.command("curl", "-4fsS", "--max-time", "10", "https://checkip.amazonaws.com").strip
      raise Error, "Could not discover a public IPv4 address for SSH." unless AwsStaging.public_ipv4?(operator_ip)
      return if ssh_authorized?(confirm, operator_ip)

      request = { ref: @branch, inputs: { action: "authorize", run_id:, operator_ipv4: operator_ip } }
      response = AwsStaging.github("actions/workflows/manage-staging.yml/dispatches", "--method", "POST",
                                   "-H", "X-GitHub-Api-Version: 2026-03-10", "--input", "-",
                                   input: JSON.generate(request))
      id = response["workflow_run_id"]
      raise Error, "GitHub did not return an authorization run ID." unless id.is_a?(Integer) && id.positive?

      warn "Waiting for AWS staging SSH authorization in GitHub Actions run #{id}."
      AwsStaging.command("gh", "run", "watch", id.to_s, "--repo", "github.com/#{REPOSITORY}", "--exit-status")
      raise Error, "SSH authorization did not match this staging host." unless ssh_authorized?(confirm, operator_ip)
    end

    private

    def identity(host)
      tags = host.fetch("tags")
      expiry = tag_values(tags, "groceries-expires-at")
      unless disposable_host?(host, tags) && expiry.one? && unexpired?(expiry.first)
        raise Error, "Refusing a host without matching disposable staging ownership and expiry."
      end

      host.values_at("arn", "privateIpAddress") + expiry
    end

    def disposable_host?(host, tags)
      name == "groceries-staging-#{run_id}" && host.values_at("name", "publicIpAddress", "isStaticIp") ==
        [name, ip, false] && host["arn"].to_s.start_with?("arn:aws:lightsail:us-east-1:") &&
        host.dig("state", "name") == "running" &&
        host.dig("hardware", "disks")&.all? { |disk| disk["isSystemDisk"] == true } &&
        tag_values(tags, "groceries-environment") == ["disposable-staging"] &&
        tag_values(tags, "groceries-run-id") == [run_id] && private_database?(host)
    end

    def private_database?(host)
      host.dig("networking", "ports")&.none? { |rule| 5432.between?(rule.fetch("fromPort"), rule.fetch("toPort")) }
    end

    def unexpired?(expiry)
      time = Time.iso8601(expiry)
      time.utc.iso8601 == expiry && time > Time.now
    rescue ArgumentError
      false
    end

    def tag_values(tags, key)
      tags.select { |tag| tag["key"] == key }.map { |tag| tag["value"] }
    end

    def load_connection
      run, attempt = run_id.split("-").map(&:to_i)
      verify_attempt(run, attempt)
      artifacts = AwsStaging.github("actions/runs/#{run}/artifacts?per_page=100").fetch("artifacts")
      artifact_name = "staging-connection-#{run_id}"
      matches = artifacts.select { |artifact| artifact["name"] == artifact_name && artifact["expired"] == false }
      raise Error, "The verified staging attempt must have one current connection artifact." unless matches.one?

      AwsStaging.command("gh", "run", "download", run.to_s, "--repo", "github.com/#{REPOSITORY}",
                         "--name", artifact_name, "--dir", @directory)
      @connection = JSON.parse(File.read(File.join(@directory, "staging-connection.json"), 4096))
      verify_connection
      verify_release(artifacts, attempt)
    rescue Errno::ENOENT, JSON::ParserError
      raise Error, "Missing or invalid staging connection artifact.", cause: nil
    end

    def verify_attempt(run, attempt)
      workflow = AwsStaging.github("actions/workflows/run-staging.yml")
      metadata = AwsStaging.github("actions/runs/#{run}/attempts/#{attempt}")
      fields = %w[id run_attempt workflow_id head_branch path event status conclusion]
      expected = [run, attempt, workflow.fetch("id"), @branch, ".github/workflows/run-staging.yml",
                  "workflow_dispatch", "completed", "success"]
      return if metadata.values_at(*fields) == expected && metadata.dig("head_repository", "full_name") == REPOSITORY

      raise Error, "Staging requires a successful Run AWS staging attempt from the service default branch."
    end

    def verify_connection
      expected = [run_id, ip, @identity.last, "https://#{API_HOST}", FRONTEND]
      if connection.is_a?(Hash) && connection.values_at("run_id", "ipv4", "expiry", "api_url",
                                                        "frontend_url") == expected &&
         %r{\Assh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAI[A-Za-z0-9+/]{43}\z}.match?(connection["ssh_host_key"])
        return
      end

      raise Error, "Staging connection artifact has mismatched metadata or a missing SSH pin."
    end

    def verify_release(artifacts, attempt)
      commit, digest, release_id = connection.values_at("service_commit", "release_sha256", "release_artifact_id")
      unless /\A[0-9a-f]{40}\z/.match?(commit) && /\A[0-9a-f]{64}\z/.match?(digest) &&
             /\A[1-9][0-9]*\z/.match?(release_id)
        raise Error, "Staging connection artifact has an invalid release identity."
      end

      release = artifacts.find { |artifact| artifact["id"].to_s == release_id && artifact["expired"] == false }
      match = /\Agroceries-service-#{commit}-([1-9][0-9]*)\z/.match(release&.fetch("name"))
      raise Error, "Release artifact does not belong to this staging run." unless match && match[1].to_i <= attempt
    end

    def ssh_authorized?(host, ip)
      ports = host.dig("networking", "ports").select do |rule|
        22.between?(rule.fetch("fromPort"), rule.fetch("toPort"))
      end
      return false unless ports.one?

      rule = ports.first
      rule.values_at("fromPort", "toPort", "protocol", "cidrs") == [22, 22, "tcp", ["#{ip}/32"]] &&
        Array(rule["ipv6Cidrs"]).empty? && Array(rule["cidrListAliases"]).empty?
    end
  end

  # Holds one SSH connection and a remote lock until fixture cleanup finishes.
  class Tunnel
    REMOTE_SETUP = <<~'SH'
      set -eu
      database=$1 commit=$2 digest=$3 expiry=$4
      test "$(date +%s)" -lt "$expiry"
      test "$(cat /opt/groceries/current/COMMIT)" = "$commit"
      test "$(cat /opt/groceries/current/SHA256)" = "$digest"
      grep -Fqx "DATABASE_URL=postgresql:///$database?host=/var/run/postgresql" /etc/groceries/runtime.env
      psql() {
        runuser -u postgres -- env -i /usr/lib/postgresql/17/bin/psql --no-psqlrc \
          --host /var/run/postgresql --port 5432 --username postgres --dbname "$database" \
          --set ON_ERROR_STOP=1 "$@"
      }
      test "$(psql -At --command 'SHOW listen_addresses')" = localhost
      test "$(psql -At --command "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = current_database()")" = groceries
      IFS= read -r password
      printf '%s\n%s\n' "$password" "$password" | psql --command '\password groceries' >/dev/null
      unset password
      printf 'ready\n'
      cat >/dev/null
    SH

    attr_reader :session_file

    def initialize
      @directory = Dir.mktmpdir("groceries-aws-staging-")
      @session_file = File.join(@directory, "session.json")
    end

    def open
      target = Deployment.new(@directory)
      target.authorize
      settings = target.connection
      credentials = access_details(target)
      password = SecureRandom.hex(24)
      port = TCPServer.open("127.0.0.1", 0) { |listener| listener.addr[1] }
      start_ssh(target, credentials, password, port)
      target.confirm
      write_private("session.json", JSON.generate(settings.merge("port" => port, "password" => password,
                                                                 "owner" => Process.pid, "ssh_pid" => @pid)))
      session = Session.read(session_file)
      session.connect.disconnect
      warn "AWS staging #{target.run_id} · commit #{settings.fetch('service_commit')} · " \
           "release SHA-256 #{settings.fetch('release_sha256')}"
      session
    end

    def close
      @input&.close
      if @pid
        Process.kill("TERM", @pid)
        Process.wait(@pid)
      end
    rescue Errno::ESRCH, Errno::ECHILD
      nil
    ensure
      FileUtils.remove_entry_secure(@directory)
    end

    private

    def access_details(target)
      target.confirm
      access = AwsStaging.lightsail("get-instance-access-details", "--instance-name", target.name,
                                    "--protocol", "ssh").fetch("accessDetails")
      unless access.values_at("instanceName", "ipAddress", "protocol") == [target.name, target.ip, "ssh"] &&
             /\A[a-z_][a-z0-9_-]*\z/.match?(access["username"]) &&
             %w[privateKey certKey].all? { |key| access[key].is_a?(String) && !access[key].empty? }
        raise Error, "Temporary Lightsail credentials did not match the staging host."
      end

      access
    end

    def write_private(name, data)
      File.join(@directory, name).tap { |path| File.write(path, data, perm: 0o600, mode: "wx") }
    end

    def ssh_args(target, access, port)
      pin = write_private("known_hosts", "#{target.ip} #{target.connection.fetch('ssh_host_key')}\n")
      key = write_private("key", "#{access.fetch('privateKey').strip}\n")
      write_private("key-cert.pub", "#{access.fetch('certKey').strip}\n")

      ["ssh", "-T", "-F", "/dev/null", "-i", key, "-o", "IdentityAgent=none", "-o", "IdentitiesOnly=yes",
       "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "UserKnownHostsFile=#{pin}",
       "-o", "HostKeyAlgorithms=ssh-ed25519", "-o", "GlobalKnownHostsFile=/dev/null", "-o", "ConnectTimeout=8",
       "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2", "-o", "ExitOnForwardFailure=yes",
       "-L", "127.0.0.1:#{port}:127.0.0.1:5432", "#{access.fetch('username')}@#{target.ip}"]
    end

    def start_ssh(target, access, password, port)
      settings = target.connection
      remote = ["sudo", "-n", "flock", "-n", "/run/lock/groceries-local-features.lock", "bash", "-c",
                REMOTE_SETUP, "--", AwsStaging.database_name(target.run_id),
                *settings.values_at("service_commit", "release_sha256"),
                Time.iso8601(settings.fetch("expiry")).to_i.to_s].shelljoin
      reader, @input = IO.pipe
      ready = IO.pipe do |reply, writer|
        @pid = Process.spawn(*ssh_args(target, access, port), remote, in: reader, out: writer, err: File::NULL,
                                                                      pgroup: true)
        writer.close
        @input.puts(password)
        @input.flush
        reply.wait_readable(20) && reply.gets == "ready\n"
      end
      return if ready

      raise Error, "Could not verify the pinned SSH host, release or database. Check for another staging test run."
    rescue Errno::EPIPE
      raise Error, "The pinned SSH staging connection closed during setup."
    ensure
      reader&.close
    end
  end

  # Reads a private parent session for workers and cleanup. Opens only the exact loopback database.
  class Session
    attr_reader :url

    def self.read(path)
      directory = File.lstat(File.dirname(path))
      file = File.lstat(path)
      unless directory.directory? && file.file? && [directory, file].all? { |stat| stat.uid == Process.uid } &&
             directory.mode & 0o777 == 0o700 && file.mode & 0o777 == 0o600
        raise Error, "AWS staging requires a private session from the active parallel parent."
      end

      new(JSON.parse(File.read(path)))
    rescue Errno::ENOENT, JSON::ParserError
      raise Error, "AWS staging requires a valid session from the active parallel parent.", cause: nil
    end

    def initialize(settings)
      @settings = settings
      @database = AwsStaging.database_name(settings["run_id"])
      @port = settings["port"]
      @password = settings["password"]
      unless @port.is_a?(Integer) && @port.between?(1024, 65_535) && /\A[0-9a-f]{48}\z/.match?(@password) &&
             settings.values_at("api_url", "frontend_url") == ["https://#{API_HOST}", FRONTEND]
        raise Error, "Invalid AWS staging tunnel settings."
      end

      @url = "postgresql://groceries@127.0.0.1:#{@port}/#{@database}"
    end

    def connect
      validate_live
      ENV.keys.grep(/\APG/).each { |key| ENV.delete(key) }
      db = Sequel.connect(url, password: @password, connect_timeout: 5)
      unless db.fetch("SELECT current_database(), current_user, host(inet_server_addr())").first&.values ==
             [@database, "groceries", "127.0.0.1"]
        raise Error, "The tunnel did not reach the verified run-specific PostgreSQL database."
      end

      db
    rescue Sequel::Error, Error => e
      db&.disconnect
      raise e if e.is_a?(Error)

      raise Error, "Could not verify PostgreSQL through the AWS staging tunnel.", cause: nil
    end

    private

    def validate_live
      @settings.values_at("owner", "ssh_pid").each do |pid|
        raise Error, "Invalid AWS staging session owner." unless pid.is_a?(Integer) && pid.positive?

        Process.kill(0, pid)
      end
      return if Time.iso8601(@settings.fetch("expiry")) > Time.now && AwsStaging.dns_address == @settings["ipv4"]

      raise Error, "AWS staging expired or DNS changed after tunnel setup."
    rescue Errno::ESRCH, Errno::EPERM
      raise Error, "The AWS staging session has closed."
    end
  end

  def self.reject_overrides
    return unless ENV.key?("STAGING_DATABASE_URL") || ENV.key?("STAGING_DATABASE_NAME")

    raise Error, "Remove STAGING_DATABASE_URL and STAGING_DATABASE_NAME overrides for AWS staging."
  end

  def self.session(shared_only: false)
    reject_overrides
    path = ENV.fetch(SESSION, nil)
    return Session.read(path) if path
    raise Error, "Staging cleanup requires the parallel parent session." if shared_only

    tunnel = Tunnel.new
    at_exit { tunnel.close }
    tunnel.open
  end
end

if $PROGRAM_NAME == __FILE__
  exit 1 unless ENV["ENV"] == "staging" && !ARGV.empty?

  child = nil
  %w[INT TERM].each do |signal|
    Signal.trap(signal) do
      if child
        Process.kill(signal, -child)
      else
        exit(128 + Signal.list.fetch(signal))
      end
    rescue Errno::ESRCH
      nil
    end
  end

  begin
    AwsStaging.reject_overrides
    tunnel = AwsStaging::Tunnel.new
    tunnel.open
    child = Process.spawn({ AwsStaging::SESSION => tunnel.session_file }, *ARGV, pgroup: true)
    _, status = Process.wait2(child)
    exit(status.exitstatus || (128 + status.termsig))
  rescue AwsStaging::Error => e
    abort e.message
  ensure
    tunnel&.close
  end
end
