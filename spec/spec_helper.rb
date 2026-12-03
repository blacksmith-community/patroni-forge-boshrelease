require 'rspec'
require 'yaml'
require 'erb'
require 'open3'
require 'bosh/template/test'

# Shared setup for rendering the release's job templates with sample
# properties, links and instance specs.
module ForgeSpec
  T = Bosh::Template::Test
  ROOT = File.expand_path('..', __dir__)
  IPS = %w[10.0.0.11 10.0.0.12 10.0.0.13].freeze

  # Placeholders: the templates copy these through unchanged.
  TLS = { 'ca' => 'CA-PLACEHOLDER', 'certificate' => 'CERT-PLACEHOLDER', 'private_key' => 'KEY-PLACEHOLDER' }.freeze
  PW = 'TESTPW'.freeze
  PATRONI = { 'superuser' => { 'password' => PW }, 'replication' => { 'password' => PW },
              'rewind' => { 'password' => PW }, 'api' => { 'password' => PW }, 'tls' => TLS }.freeze

  def release
    @release ||= T::ReleaseDir.new(ROOT)
  end

  def etcd_link(ips = IPS)
    T::Link.new(name: 'etcd', properties: { 'client_port' => 2379 },
                instances: ips.each_with_index.map { |a, i| T::LinkInstance.new(address: a, index: i) })
  end

  def instance(index = 1, ips = IPS)
    T::InstanceSpec.new(address: ips[index], index: index, id: "id-#{index}", deployment: 'pg-deployment')
  end

  def render(job, tpl, props, index: 1, links: [etcd_link])
    release.job(job).template(tpl).render(props, consumes: links, spec: instance(index))
  end

  def yaml(job, tpl, props, **opts)
    YAML.safe_load(render(job, tpl, props, **opts))
  end

  def bash_ok?(text)
    _, err, st = Open3.capture3('bash', '-n', stdin_data: text)
    warn err unless st.success?
    st.success?
  end

  # The director renders the monit file as ERB with p(); emulate that.
  def monit(job, props)
    src = File.read(File.join(ROOT, 'jobs', job, 'monit'))
    ctx = Object.new
    ctx.define_singleton_method(:p) { |k| props.fetch(k) }
    ERB.new(src, trim_mode: '-').result(ctx.instance_eval { binding })
  end
end

RSpec.configure { |c| c.include ForgeSpec }
