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

  # With BOSH DNS addresses on, an instance's address is its DNS name.
  DNS = (0..2).map { |i| "id-#{i}.pg.net.pg-deployment.bosh" }.freeze

  def etcd_link(ips = IPS, dns: false)
    T::Link.new(name: 'etcd', properties: { 'client_port' => 2379 },
                instances: ips.each_with_index.map { |a, i| T::LinkInstance.new(address: dns ? DNS[i] : a, index: i) })
  end

  def instance(index = 1, ips = IPS, dns: false)
    T::InstanceSpec.new(address: dns ? DNS[index] : ips[index], ip: ips[index], index: index, id: "id-#{index}",
                        deployment: 'pg-deployment')
  end

  def render(job, tpl, props, index: 1, dns: false, links: [etcd_link(dns: dns)])
    release.job(job).template(tpl).render(props, consumes: links, spec: instance(index, dns: dns))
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

# Plans job helpers. The director gives templates spec.release; the
# bosh-template test InstanceSpec has no release, so this adds one.
module PlansSpec
  ReleaseSpec = Struct.new(:version) do
    def to_h
      ForgeSpec::T::InstanceSpec.new.to_h.merge('release' => { 'name' => 'patroni-forge', 'version' => version })
    end
  end

  def plans_job
    release.job('patroni-blacksmith-plans')
  end

  def plan_render(tpl, props)
    plans_job.template(tpl).render(props, spec: ReleaseSpec.new('0.1.0'))
  end
end

RSpec.configure { |c| c.include PlansSpec }
