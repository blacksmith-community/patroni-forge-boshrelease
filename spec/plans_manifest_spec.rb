require_relative 'spec_helper'

describe 'patroni-blacksmith-plans manifests' do
  let(:base) { { 'environment' => 'lab', 'bosh_env' => 'lab-bosh' } }
  let(:s3) { { 'endpoint' => 's3.lab', 'port' => 9000, 'bucket' => 'pg', 'key' => 'K', 'secret' => 'S', 'uri_style' => 'path' } }

  def render(plan, props = base)
    YAML.safe_load(plan_render("plans/#{plan}/manifest.yml", props), aliases: true)
  end

  def group(manifest) = manifest['instance_groups'].find { |g| g['name'] == 'pg' }
  def job_in(manifest, name) = group(manifest)['jobs'].find { |j| j['name'] == name }
  def release_entry(manifest, name) = manifest['releases'].find { |r| r['name'] == name }
  def variable(manifest, name) = manifest['variables'].find { |v| v['name'] == name }

  %w[standalone cluster].each do |plan|
    context "the #{plan} manifest" do
      let(:manifest) { render(plan) }
      let(:patroni) { job_in(manifest, 'patroni')['properties'] }

      it 'defaults to the latest noble stemcell' do
        expect(manifest['stemcells']).to eq([{ 'alias' => 'default', 'os' => 'ubuntu-noble', 'version' => 'latest' }])
      end

      it 'takes the stemcell from the job properties' do
        m = render(plan, base.merge('stemcell_os' => 'ubuntu-resolute', 'stemcell_version' => '1.97'))
        expect(m['stemcells']).to eq([{ 'alias' => 'default', 'os' => 'ubuntu-resolute', 'version' => '1.97' }])
      end

      # With `latest`, a forge upgrade on the director would move existing
      # instances at their next update.
      it 'names the forge release by its own version' do
        expect(release_entry(manifest, 'patroni-forge')).to eq('name' => 'patroni-forge', 'version' => '0.1.0')
      end

      it 'pins bpm 1.4.45' do
        expect(release_entry(manifest, 'bpm')).to eq(
          'name' => 'bpm', 'version' => '1.4.45',
          'url' => 'https://bosh.io/d/github.com/cloudfoundry/bpm-release?v=1.4.45',
          'sha1' => 'a55efce54eac3062fcab281efcbcf64a709cedec'
        )
      end

      # Instance certificates carry BOSH DNS names, so addresses are names.
      it 'uses BOSH DNS addresses' do
        expect(manifest['features']).to eq('use_dns_addresses' => true)
      end

      it 'runs etcd, Patroni and bpm on every node' do
        expect(group(manifest)['jobs'].map { |j| j['name'] }).to include('bpm', 'etcd', 'patroni')
        expect(job_in(manifest, 'etcd')['properties']['tls']).to eq(
          'ca' => '((patroni_node_tls.ca))', 'certificate' => '((patroni_node_tls.certificate))',
          'private_key' => '((patroni_node_tls.private_key))'
        )
      end

      # etcd and Patroni peers trust only their own deployment's CA, so a
      # node of another instance cannot join this cluster.
      it 'gives the nodes a CA of their own, with the group name' do
        expect(variable(manifest, 'patroni_ca')['options']).to include('is_ca' => true)
        cert = variable(manifest, 'patroni_node_tls')
        expect(cert['options']).to include('ca' => 'patroni_ca', 'extended_key_usage' => %w[server_auth client_auth])
        expect(cert['consumes']).to eq('alternative_name' => { 'from' => 'patroni-san', 'properties' => { 'wildcard' => true } })
      end

      it 'serves PostgreSQL with a certificate from the services CA, with the group name' do
        cert = variable(manifest, 'postgres_server_tls')
        expect(cert['options']['ca']).to eq('(( concat "/" meta.bosh_env "-bosh/" meta.environment "-blacksmith/blacksmith_services_ca" ))')
        expect(cert['consumes']).to eq('alternative_name' => { 'from' => 'patroni-san', 'properties' => { 'wildcard' => true } })
        expect(patroni['postgres_tls']).to eq(
          'ca' => '((postgres_server_tls.ca))', 'certificate' => '((postgres_server_tls.certificate))',
          'private_key' => '((postgres_server_tls.private_key))'
        )
        node = job_in(manifest, 'patroni')
        expect(node['provides']).to include('patroni-san' => { 'as' => 'patroni-san', 'ip_addresses' => false })
        expect(node['custom_provider_definitions']).to eq([{ 'name' => 'patroni-san', 'type' => 'address' }])
      end

      it 'takes the users and their passwords from the plan' do
        expect(patroni['users']).to eq('(( grab meta.users || "admin" ))')
        expect(patroni['admin_password']).to eq('(( grab meta.passwords.admin ))')
        expect(patroni['vulnscan_passwords']).to eq('(( grab meta.passwords.vulnscan ))')
        expect(manifest['meta']['passwords']['vulnscan'].keys).to eq(%w[migrate core read trivy grype])
      end

      it 'generates every internal password' do
        names = manifest['variables'].select { |v| v['type'] == 'password' }.map { |v| v['name'] }
        expect(names).to contain_exactly('pg_superuser_password', 'pg_replication_password',
                                         'pg_rewind_password', 'patroni_api_password')
      end

      it 'uses the deb build unless told otherwise' do
        expect(patroni['postgres_package']).to eq('deb')
        expect(job_in(render(plan, base.merge('postgres_package' => 'src')), 'patroni')['properties']['postgres_package']).to eq('src')
      end

      it 'runs no pgbackrest without a repository' do
        expect(job_in(manifest, 'pgbackrest')).to be_nil
        # The kit passes a null bucket when none is configured.
        expect(job_in(render(plan, base.merge('pgbackrest' => { 's3' => nil })), 'pgbackrest')).to be_nil
      end

      it 'backs up to the S3 repository it is given, encrypted' do
        m = render(plan, base.merge('pgbackrest' => { 's3' => s3 }))
        pgbr = job_in(m, 'pgbackrest')['properties']
        expect(pgbr['repo']).to eq('s3' => s3, 'cipher_pass' => '(( vault $CREDENTIALS "/pgbackrest:cipher" ))')
        expect(pgbr['retention_full']).to eq('(( grab meta.retention || 2 ))')
        expect(pgbr['postgres']['password']).to eq('((pg_superuser_password))')
      end

      it 'rolls one VM at a time' do
        expect(manifest['update']['max_in_flight']).to eq(1)
      end
    end
  end

  context 'the standalone manifest' do
    let(:manifest) { render('standalone') }
    let(:patroni) { job_in(manifest, 'patroni')['properties'] }

    it 'has one node, no HAProxy, PostgreSQL on 5432' do
      expect(group(manifest)['instances']).to eq(1)
      expect(job_in(manifest, 'haproxy')).to be_nil
      expect(release_entry(manifest, 'haproxy')).to be_nil
      expect(patroni).not_to have_key('backend_port')
    end

    it 'runs without a watchdog or synchronous replication' do
      expect(patroni['watchdog_mode']).to eq('off')
      expect(patroni['synchronous_mode']).to eq(false)
    end

    it 'points pgbackrest at port 5432' do
      m = render('standalone', base.merge('pgbackrest' => { 's3' => s3 }))
      expect(job_in(m, 'pgbackrest')['properties']['postgres']['port']).to eq(5432)
    end
  end

  context 'the cluster manifest' do
    let(:manifest) { render('cluster') }
    let(:patroni) { job_in(manifest, 'patroni')['properties'] }

    it 'has three nodes, each with HAProxy on 5432 and PostgreSQL on 5433' do
      expect(group(manifest)['instances']).to eq(3)
      expect(patroni['backend_port']).to eq(5433)
      ha = job_in(manifest, 'haproxy')
      expect(ha['consumes']).to eq('tcp_backend' => { 'from' => 'postgres' })
      expect(ha['properties']['ha_proxy']).to include('tcp_link_port' => 5432, 'tcp_link_check_port' => 8008)
      expect(ha['properties']['ha_proxy']['tcp_backend_config']).to include('option httpchk GET /primary')
      expect(job_in(manifest, 'patroni')['provides']).to include('postgres' => { 'as' => 'postgres' })
    end

    it 'pins haproxy 17.1.0' do
      expect(release_entry(manifest, 'haproxy')).to eq(
        'name' => 'haproxy', 'version' => '17.1.0+3.2.28',
        'url' => 'https://bosh.io/d/github.com/cloudfoundry/haproxy-boshrelease?v=17.1.0%2B3.2.28',
        'sha1' => '2a556f5bda8a6b93404a293be6e39093db0200e8'
      )
    end

    it 'requires the watchdog and replicates synchronously, strict per plan' do
      expect(patroni).to include('watchdog_mode' => 'required', 'synchronous_mode' => true, 'failsafe_mode' => true,
                                 'synchronous_mode_strict' => '(( grab meta.sync_strict || false ))')
    end

    it 'points pgbackrest at port 5433' do
      m = render('cluster', base.merge('pgbackrest' => { 's3' => s3 }))
      expect(job_in(m, 'pgbackrest')['properties']['postgres']['port']).to eq(5433)
    end
  end
end
