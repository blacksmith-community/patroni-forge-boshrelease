require_relative 'spec_helper'

describe 'patroni job' do
  let(:props) { ForgeSpec::PATRONI }

  def config(extra = {})
    yaml('patroni', 'config/patroni.yml', props.merge(extra))
  end

  context 'patroni.yml' do
    it 'uses the deb build, the etcd members and one replication line per peer' do
      c = config
      expect(c['name']).to eq('pg-1')
      expect(c['postgresql']['bin_dir']).to eq('/var/vcap/packages/postgresql-18-deb/usr/lib/postgresql/18/bin')
      expect(c['etcd3']['hosts']).to eq(ForgeSpec::IPS.map { |a| "#{a}:2379" })
      hba = c['postgresql']['pg_hba']
      expect(hba.count { |l| l.start_with?('hostssl replication') }).to eq(4)
      expect(hba).to include('hostssl replication replicator 127.0.0.1/32 scram-sha-256')
      expect(c['watchdog']['mode']).to eq('required')
      expect(c['bootstrap']['dcs']['synchronous_mode']).to be(true)
      expect(c['restapi']['connect_address']).to eq('10.0.0.12:8008')
    end

    it 'gives the BOSH DNS names to etcd, replicas and HAProxy' do
      c = yaml('patroni', 'config/patroni.yml', props, dns: true)
      expect(c['etcd3']['hosts']).to eq(ForgeSpec::DNS.map { |d| "#{d}:2379" })
      expect(c['restapi']['connect_address']).to eq('id-1.pg.net.pg-deployment.bosh:8008')
      expect(c['postgresql']['connect_address']).to eq('id-1.pg.net.pg-deployment.bosh:5432')
    end

    # A spread checkpoint held the first replicas of a new vulnscan
    # cluster for about 95 s after CREATE DATABASE (lab, 2026-12-02).
    it 'asks the leader for a fast checkpoint when a replica copies it' do
      expect(config['postgresql']['basebackup']).to eq([{ 'checkpoint' => 'fast' }])
    end

    # PostgreSQL refuses a host name with a CIDR mask; a name matches by
    # reverse and forward lookup (BOSH keeps every instance in /etc/hosts).
    it 'puts peer host names in pg_hba without a mask' do
      hba = yaml('patroni', 'config/patroni.yml', props, dns: true)['postgresql']['pg_hba']
      ForgeSpec::DNS.each do |d|
        expect(hba).to include("hostssl replication replicator #{d} scram-sha-256")
      end
      expect(hba.grep(%r{\.bosh/})).to be_empty
    end

    it 'names the cluster after the deployment' do
      expect(config['scope']).to eq('pg-deployment')
      expect(config('scope' => 'other')['scope']).to eq('other')
    end

    # The builtin provider does not depend on glibc or ICU, so moving the
    # stemcell from noble to resolute does not change sort order.
    it 'initializes with the builtin C.UTF-8 locale and checksums' do
      expect(config['bootstrap']['initdb']).to eq(
        [{ 'encoding' => 'UTF8' }, { 'locale-provider' => 'builtin' },
         { 'builtin-locale' => 'C.UTF-8' }, { 'locale' => 'C.UTF-8' }, 'data-checksums']
      )
    end

    it 'listens on port when nothing fronts it' do
      c = config
      expect(c['postgresql']['listen']).to eq('0.0.0.0:5432')
      expect(c['postgresql']['connect_address']).to eq('10.0.0.12:5432')
    end

    # HAProxy takes the client port and forwards to the leader's backend_port.
    it 'listens on backend_port behind HAProxy' do
      c = config('backend_port' => 5433)
      expect(c['postgresql']['listen']).to eq('0.0.0.0:5433')
      expect(c['postgresql']['connect_address']).to eq('10.0.0.12:5433')
    end

    it 'uses the source build' do
      expect(config('postgres_package' => 'src')['postgresql']['bin_dir']).to eq('/var/vcap/packages/postgresql-18-src/bin')
    end

    it 'refuses an unknown package' do
      expect { config('postgres_package' => 'apt') }.to raise_error(/deb or src/)
    end

    it 'keeps a password with quotes and a colon as one YAML string' do
      odd = %q(a"b:c'd #e)
      expect(config('superuser' => { 'password' => odd })['postgresql']['authentication']['superuser']['password']).to eq(odd)
    end
  end

  # Clients verify PostgreSQL against the services CA; etcd and Patroni
  # peers trust only the deployment's own CA.
  context 'PostgreSQL TLS' do
    let(:pg_tls) { { 'ca' => 'SERVICES-CA', 'certificate' => 'PG-CERT', 'private_key' => 'PG-KEY' } }
    let(:cfg) { '/var/vcap/jobs/patroni/config' }

    it 'serves its own certificate and checks replication against its CA' do
      c = config('postgres_tls' => pg_tls)['postgresql']
      expect(c['parameters']).to include('ssl_cert_file' => "#{cfg}/pg.pem", 'ssl_key_file' => "#{cfg}/pg.key",
                                         'ssl_ca_file' => "#{cfg}/pg-ca.pem")
      %w[replication rewind].each { |u| expect(c['authentication'][u]['sslrootcert']).to eq("#{cfg}/pg-ca.pem") }
    end

    it 'writes the files' do
      p = props.merge('postgres_tls' => pg_tls)
      expect(render('patroni', 'config/pg.pem', p).strip).to eq('PG-CERT')
      expect(render('patroni', 'config/pg.key', p).strip).to eq('PG-KEY')
      expect(render('patroni', 'config/pg-ca.pem', p).strip).to eq('SERVICES-CA')
    end

    it 'falls back to the node certificate' do
      expect(render('patroni', 'config/pg.pem', props).strip).to eq('CERT-PLACEHOLDER')
      expect(render('patroni', 'config/pg-ca.pem', props).strip).to eq('CA-PLACEHOLDER')
    end

    it 'keeps the deployment CA for etcd' do
      expect(config('postgres_tls' => pg_tls)['etcd3']).to include('cacert' => "#{cfg}/ca.pem", 'cert' => "#{cfg}/node.pem")
    end
  end

  context 'with pgbackrest' do
    let(:pgbr) { ForgeSpec::T::Link.new(name: 'pgbackrest', properties: {}) }
    let(:c) { yaml('patroni', 'config/patroni.yml', props, links: [etcd_link, pgbr]) }
    let(:w) { '/var/vcap/jobs/pgbackrest/bin/pgbackrest' }

    it 'archives WAL to the repository' do
      expect(c['postgresql']['parameters']).to include('archive_mode' => 'on', 'archive_command' => "#{w} archive-push %p")
    end

    # A rewound or lagging node catches up from the archive (spike test 7).
    it 'restores WAL from the repository' do
      expect(c['postgresql']['recovery_conf']).to eq('restore_command' => "#{w} archive-get %f \"%p\"")
    end

    it 'builds replicas from the repository first, then from the leader' do
      expect(c['postgresql']['create_replica_methods']).to eq(%w[pgbackrest basebackup])
      expect(c['postgresql']['pgbackrest']).to eq('command' => "#{w} --delta restore", 'keep_data' => true, 'no_params' => true)
    end

    it 'leaves all of that out without the link' do
      p = config['postgresql']
      expect(p['parameters']).not_to include('archive_mode', 'archive_command')
      expect(p).not_to include('recovery_conf', 'create_replica_methods', 'pgbackrest')
    end

    # A new cluster's first leader is only known once every etcd member
    # is up, long after the first nodes' post-starts have given up; the
    # bootstrap is the one moment that is always on the leader.
    context 'post-bootstrap' do
      let(:pb) { render('patroni', 'bin/post-bootstrap', props.merge('admin_password' => 'A'), links: [etcd_link, pgbr]) }

      it 'creates the stanza after the roles, so archiving works from the start' do
        expect(pb).to include("#{w} stanza-create")
        expect(pb.index("#{w} stanza-create")).to be > pb.rindex('SQL')
        expect(bash_ok?(pb)).to be(true)
      end

      it 'does not fail the bootstrap when the repository is unreachable' do
        expect(pb).to match(/#{Regexp.escape(w)} stanza-create \|\|/)
      end

      it 'creates no stanza without the link' do
        expect(render('patroni', 'bin/post-bootstrap', props.merge('admin_password' => 'A'))).not_to include('stanza-create')
      end
    end
  end

  context 'watchdog' do
    it 'reads an unquoted YAML off (false) as off' do
      p = props.merge('watchdog_mode' => false)
      expect(config('watchdog_mode' => false)['watchdog']['mode']).to eq('off')
      expect(yaml('patroni', 'config/bpm.yml', p)['processes'][0]).not_to have_key('unsafe')
      expect(render('patroni', 'bin/pre-start', p)).not_to include('softdog')
    end

    it 'fails pre-start without /dev/watchdog when required' do
      expect(render('patroni', 'bin/pre-start', props)).to include('exit 1')
    end

    # A leftover regular file at /dev/watchdog passes an existence test.
    it 'checks for a character device, without opening it' do
      r = render('patroni', 'bin/pre-start', props)
      expect(r).to include('if [ -c /dev/watchdog ]; then')
      expect(r).not_to match(%r{[<>] */dev/watchdog})
    end

    it 'does not fail pre-start when automatic' do
      expect(render('patroni', 'bin/pre-start', props.merge('watchdog_mode' => 'automatic'))).not_to include('exit 1')
    end

    it 'brings the watchdog back on every boot' do
      r = render('patroni', 'bin/pre-start', props)
      expect(r).to include('ExecStart=/sbin/modprobe softdog', 'systemctl enable', '/etc/udev/rules.d/', 'OWNER="vcap"', "\nsync\n")
    end

    it 'mounts /dev/watchdog into bpm unprivileged, with the socket dir' do
      p0 = yaml('patroni', 'config/bpm.yml', props)['processes'][0]
      v = p0['unsafe']['unrestricted_volumes'][0]
      expect(p0['unsafe']).not_to have_key('privileged')
      expect(v).to include('path' => '/dev/watchdog', 'mount_only' => true)
      expect(p0['additional_volumes'][0]['path']).to eq('/var/vcap/sys/run/patroni')
    end
  end

  context 'scripts' do
    %w[bin/patroni-run bin/patronictl bin/ctl bin/pre-start bin/drain].each do |t|
      it("#{t} is valid bash") { expect(bash_ok?(render('patroni', t, props))).to be(true) }
    end

    # A watchdog reset or crash otherwise loses the log of what led to it.
    it 'pre-start keeps the journal on disk, whatever the watchdog mode' do
      [props, props.merge('watchdog_mode' => 'off')].each do |p|
        r = render('patroni', 'bin/pre-start', p)
        expect(r).to include('/etc/systemd/journald.conf.d/', 'Storage=persistent', 'systemctl restart systemd-journald')
      end
    end

    it 'drain switches over from its own name' do
      expect(render('patroni', 'bin/drain', props)).to include('{"leader":"pg-1"}')
    end

    it 'drain has nothing to switch over to on a single node' do
      r = render('patroni', 'bin/drain', props, index: 0, links: [etcd_link(['10.0.0.11'])])
      expect(r).not_to include('-X POST')
      expect(r).to include('echo 0')
    end
  end

  # haproxy-boshrelease's tcp_backend link (type ssh_proxy) reads the
  # backend port from a link property named backend_port.
  it 'provides the tcp_backend link HAProxy consumes' do
    spec = YAML.safe_load(File.read(File.join(ForgeSpec::ROOT, 'jobs/patroni/spec')))
    expect(spec['provides']).to include('name' => 'postgres', 'type' => 'ssh_proxy', 'properties' => ['backend_port'])
  end

  context 'monit' do
    it('starts through bpm when use_bpm') { expect(monit('patroni', 'use_bpm' => true)).to include('bpm start patroni') }
    it('starts through ctl otherwise') { expect(monit('patroni', 'use_bpm' => false)).to include('patroni/bin/ctl start') }
  end
end
