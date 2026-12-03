require_relative 'spec_helper'
require 'tmpdir'

# Merges the rendered plan files with graft (the merger the broker uses),
# the way the broker does: the plan manifest first, then params.yml for a
# deploy, or the jobs list and the plan's credentials.yml for a bind.
# vault and file operators are swapped for literals, since neither exists
# here: a vault path /x/y:z becomes PW-x-y.
describe 'patroni-blacksmith-plans merged with graft' do
  let(:props) { { 'environment' => 'lab', 'bosh_env' => 'lab-bosh' } }

  def params(users = 'admin')
    { 'meta' => { 'size' => 'default', 'net' => 'patroni-service', 'disk_config' => { 'persistent_disk' => 10_240 },
                  'users' => users, 'sync_strict' => false, 'retention' => 2 } }
  end

  before(:all) { skip 'graft is not installed' unless system('command -v graft >/dev/null') }

  def offline(yaml)
    yaml.gsub(%r{\(\( vault \$CREDENTIALS "/([^:"]+):\w+" \)\)}) { "PW-#{Regexp.last_match(1).tr('/', '-')}" }
        .gsub(/\(\( file "[^"]+" \)\)/, 'SERVICES-CA')
  end

  def merge(*docs)
    Dir.mktmpdir do |dir|
      files = docs.each_with_index.map do |doc, i|
        path = File.join(dir, "#{i}.yml")
        File.write(path, doc.is_a?(String) ? doc : doc.to_yaml)
        path
      end
      out, err, status = Open3.capture3('graft', 'merge', *files)
      raise "graft merge failed: #{err}" unless status.success?
      YAML.safe_load(out, aliases: true)
    end
  end

  def manifest(plan)
    offline(plan_render("plans/#{plan}/manifest.yml", props))
  end

  def credentials(plan, users, jobs)
    merged = merge(manifest(plan), params(users), { 'jobs' => jobs },
                   offline(plan_render("plans/#{plan}/credentials-#{users}.yml", props)),
                   { 'name' => 'deployment' }, { 'params' => { 'instance_id' => 'i', 'hostname' => '' } })
    merged['credentials']
  end

  # The broker lists each VM as group/index, then each group under its bare
  # name; both carry a VM's id (a group, its first VM's).
  def vm(name, id) = { 'name' => name, 'id' => id, 'ips' => ['10.0.0.5'] }

  let(:one) { [vm('pg/0', 'n0'), vm('pg', 'n0')] }
  let(:three) { [vm('pg/0', 'n0'), vm('pg/1', 'n1'), vm('pg/2', 'n2'), vm('pg', 'n0')] }

  def patroni(m)
    m['instance_groups'].find { |g| g['name'] == 'pg' }['jobs'].find { |j| j['name'] == 'patroni' }['properties']
  end

  context 'a deploy' do
    %w[standalone cluster].each do |plan|
      it "resolves the #{plan} plan's grabs" do
        p = params('vulnscan')
        p['meta'].merge!('size' => 'small', 'azs' => ['z2'], 'disk_config' => { 'persistent_disk' => 20_480 })
        m = merge(manifest(plan), p)
        pg = m['instance_groups'].find { |g| g['name'] == 'pg' }
        expect(pg).to include('vm_type' => 'small', 'networks' => [{ 'name' => 'patroni-service' }],
                              'azs' => ['z2'], 'persistent_disk' => 20_480)
        expect(patroni(m)['users']).to eq('vulnscan')
        expect(patroni(m)['vulnscan_passwords']).to eq(%w[migrate core read trivy grype].to_h { |r| [r, "PW-vulnscan-#{r}"] })
        expect(patroni(m)['admin_password']).to eq('PW-admin')
        expect(m['variables'].find { |v| v['name'] == 'postgres_server_tls' }['options']['ca'])
          .to eq('/lab-bosh-bosh/lab-blacksmith/blacksmith_services_ca')
      end
    end

    it 'defaults users to admin' do
      p = params
      p['meta'].delete('users')
      expect(patroni(merge(manifest('standalone'), p))['users']).to eq('admin')
    end
  end

  context 'a bind' do
    it 'returns the admin role of a standalone node, by its BOSH DNS name' do
      expect(credentials('standalone', 'admin', one)).to eq(
        'host' => 'n0.pg.patroni-service.deployment.bosh', 'port' => 5432, 'name' => 'postgres',
        'username' => 'admin', 'password' => 'PW-admin', 'admin_username' => 'admin', 'admin_password' => 'PW-admin',
        'uri' => 'postgresql://admin:PW-admin@n0.pg.patroni-service.deployment.bosh:5432/postgres?sslmode=verify-full',
        'ca_certificate' => 'SERVICES-CA'
      )
    end

    it 'lists every node of a cluster; any node forwards to the leader' do
      c = credentials('cluster', 'admin', three)
      expect(c['host']).to eq('n0.pg.patroni-service.deployment.bosh')
      expect(c['hosts']).to eq(%w[n0 n1 n2].map { |n| "#{n}.pg.patroni-service.deployment.bosh" })
      expect(c['uri']).to eq('postgresql://admin:PW-admin@n0.pg.patroni-service.deployment.bosh:5432/postgres?sslmode=verify-full')
    end

    # The keys are the file names vulnscan's config reads under the
    # binding root.
    %w[standalone cluster].each do |plan|
      it "returns vulnscan's five DSNs from a #{plan} plan, and no admin" do
        c = credentials(plan, 'vulnscan', plan == 'cluster' ? three : one)
        host = 'n0.pg.patroni-service.deployment.bosh'
        %w[migrate core read trivy grype].each do |r|
          expect(c["#{r}.dsn"]).to eq("postgres://vulnscan_#{r}:PW-vulnscan-#{r}@#{host}:5432/vulnscan?sslmode=verify-full")
        end
        expect(c).to include('host' => host, 'port' => 5432, 'name' => 'vulnscan', 'ca_certificate' => 'SERVICES-CA')
        expect(c.keys.grep(/admin|username|password|uri/)).to eq([])
      end
    end
  end
end
