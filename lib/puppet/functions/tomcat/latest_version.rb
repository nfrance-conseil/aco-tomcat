# frozen_string_literal: true

require 'json'
require 'net/http'
require 'uri'

# Returns the latest stable release of a Tomcat major branch published on an
# Apache mirror, so that minor upgrades no longer need a code change.
#
# Evaluated by the Puppet server at catalog compilation:
# - reads the index <mirror>/dist/tomcat/tomcat-<major>/ and keeps the highest
#   stable version (vX.Y.Z, milestones excluded);
# - checks that apache-tomcat-X.Y.Z.tar.gz can actually be downloaded, and
#   falls back to the previous release otherwise (mirror being synchronised);
# - caches the result for one hour in a file of the server vardir, shared by
#   all JRuby instances, so the mirror is not queried for every catalog;
# - when the mirror is unreachable, returns the last cached value, even
#   expired, with a warning, and only retries after five minutes. Fails the
#   compilation only if no version was ever resolved for this branch.
Puppet::Functions.create_function(:'tomcat::latest_version') do
  # @param major Tomcat major version, e.g. '9'
  # @param mirror Apache mirror base URL, e.g. 'https://archive.apache.org'
  # @return [String] Full version, e.g. '9.0.124'
  dispatch :latest do
    param 'Pattern[/\A[0-9]{1,2}\z/]', :major
    param 'Pattern[/\Ahttps?:\/\//]', :mirror
    return_type 'String[1]'
  end

  def latest(major, mirror)
    base = "#{mirror.chomp('/')}/dist/tomcat/tomcat-#{major}"
    cache = read_cache
    entry = cache[base]
    return entry['version'] if entry && Time.now.to_i - entry['at'].to_i < cache_ttl

    version = resolve(major, base)
    if version
      cache[base] = { 'version' => version, 'at' => Time.now.to_i }
      write_cache(cache)
      return version
    end

    stale = entry && entry['version']
    raise Puppet::Error, "tomcat::latest_version: no usable Tomcat #{major} release found on #{base}/" unless stale

    Puppet.warning("tomcat::latest_version: #{base}/ unreachable or empty, using cached version #{stale}")
    # Do not add the HTTP timeout to every compilation while the mirror is down.
    cache[base] = { 'version' => stale, 'at' => Time.now.to_i - cache_ttl + retry_delay }
    write_cache(cache)
    stale
  end

  private

  def cache_ttl
    3600
  end

  def retry_delay
    300
  end

  def http_timeout
    3
  end

  # Stable versions of the branch, newest first, whose archive is really
  # available (three attempts at most).
  def resolve(major, base)
    index = http_get("#{base}/")
    return nil unless index

    versions = index.scan(%r{href="v(#{major}\.[0-9]+\.[0-9]+)/"}).flatten.uniq
    versions.sort_by { |v| Gem::Version.new(v) }.reverse.first(3).find do |v|
      http_head_ok?("#{base}/v#{v}/bin/apache-tomcat-#{v}.tar.gz")
    end
  rescue StandardError => e
    Puppet.debug("tomcat::latest_version: #{e.class} #{e.message}")
    nil
  end

  def http_get(url)
    response = request(Net::HTTP::Get, url)
    response.is_a?(Net::HTTPSuccess) ? response.body.to_s : nil
  end

  def http_head_ok?(url)
    request(Net::HTTP::Head, url).is_a?(Net::HTTPSuccess)
  end

  def request(klass, url)
    uri = URI.parse(url)
    Net::HTTP.start(uri.host, uri.port,
                    use_ssl: uri.scheme == 'https',
                    open_timeout: http_timeout,
                    read_timeout: http_timeout) do |http|
      http.request(klass.new(uri.request_uri))
    end
  end

  def cache_file
    File.join(Puppet[:vardir], 'tomcat_latest_version.json')
  end

  def read_cache
    data = JSON.parse(File.read(cache_file))
    data.is_a?(Hash) ? data : {}
  rescue StandardError
    {}
  end

  # Atomic write: several JRuby instances may write at the same time.
  def write_cache(cache)
    tmp = "#{cache_file}.#{Process.pid}.#{Thread.current.object_id}"
    File.write(tmp, JSON.generate(cache))
    File.rename(tmp, cache_file)
  rescue StandardError => e
    Puppet.debug("tomcat::latest_version: cache not written (#{e.message})")
  end
end
