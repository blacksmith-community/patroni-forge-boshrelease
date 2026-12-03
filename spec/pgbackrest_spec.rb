require_relative 'spec_helper'
require 'tmpdir'
require 'fileutils'

describe 'pgbackrest job' do
  let(:props) do
    { 'repo' => { 's3' => { 'endpoint' => 's3.lab', 'bucket' => 'backups', 'key' => 'KEY', 'secret' => 'SECRET' } },
      'postgres' => { 'password' => 'PGPW' } }
  end

  def conf(extra = {})
    render('pgbackrest', 'config/pgbackrest.conf', props.merge(extra), links: [])
  end

  def ini(text)
    text.lines.each_with_object({}) do |l, h|
      l = l.strip
      next if l.empty? || l.start_with?('#')
      if l =~ /\A\[(.+)\]\z/
        h[@section = Regexp.last_match(1)] = {}
      else
        k, v = l.split('=', 2)
        h[@section][k] = v
      end
    end
  end

  context 'pgbackrest.conf' do
    it 'keeps one S3 repository, under a path named after the deployment' do
      g = ini(conf)['global']
      expect(g).to include('repo1-type' => 's3', 'repo1-path' => '/pg-deployment', 'repo1-s3-bucket' => 'backups',
                           'repo1-s3-endpoint' => 's3.lab', 'repo1-storage-port' => '443',
                           'repo1-s3-region' => 'us-east-1', 'repo1-s3-key' => 'KEY',
                           'repo1-s3-key-secret' => 'SECRET', 'repo1-s3-uri-style' => 'host',
                           'repo1-storage-verify-tls' => 'y', 'repo1-retention-full' => '2')
      expect(g).not_to include('repo1-storage-ca-file', 'repo1-cipher-type')
    end

    it 'takes the S3 settings a local store needs' do
      g = ini(conf('repo' => { 'path' => '/x', 's3' => props['repo']['s3'].merge(
        'port' => 9000, 'region' => 'local', 'uri_style' => 'path', 'verify_tls' => false, 'ca' => 'PEM'
      ) }, 'retention_full' => 4))['global']
      expect(g).to include('repo1-path' => '/x', 'repo1-storage-port' => '9000', 'repo1-s3-region' => 'local',
                           'repo1-s3-uri-style' => 'path', 'repo1-storage-verify-tls' => 'n',
                           'repo1-storage-ca-file' => '/var/vcap/jobs/pgbackrest/config/repo-ca.pem',
                           'repo1-retention-full' => '4')
    end

    it 'encrypts the repository when given a passphrase' do
      g = ini(conf('repo' => props['repo'].merge('cipher_pass' => 'CIPHER')))['global']
      expect(g).to include('repo1-cipher-type' => 'aes-256-cbc', 'repo1-cipher-pass' => 'CIPHER')
    end

    it 'points the stanza at the local PostgreSQL' do
      c = ini(conf('postgres' => { 'password' => 'PGPW', 'port' => 5433 }))
      expect(c['pg-deployment']).to eq('pg1-path' => '/var/vcap/store/patroni/data', 'pg1-port' => '5433',
                                       'pg1-socket-path' => '/var/vcap/sys/run/patroni', 'pg1-user' => 'postgres')
    end

    it 'refuses a repository without bucket, endpoint or secret' do
      %w[bucket endpoint secret].each do |k|
        bad = props.merge('repo' => { 's3' => props['repo']['s3'].reject { |x, _| x == k } })
        expect { render('pgbackrest', 'config/pgbackrest.conf', bad, links: []) }.to raise_error(/repo.s3.#{k}/)
      end
    end
  end

  it 'gives the wrapper the stanza and the password file' do
    w = render('pgbackrest', 'bin/pgbackrest', props, links: [])
    expect(w).to include('--stanza=pg-deployment', 'PGPASSFILE=/var/vcap/data/pgbackrest/pgpass')
    expect(bash_ok?(w)).to be(true)
  end

  it 'writes the superuser password file' do
    expect(render('pgbackrest', 'config/pgpass', props, links: [])).to eq("*:*:*:postgres:PGPW\n")
  end

  it 'escapes colons and backslashes in the password file' do
    pg = { 'password' => 'a:b\\c' }
    expect(render('pgbackrest', 'config/pgpass', props.merge('postgres' => pg), links: [])).to eq("*:*:*:postgres:a\\:b\\\\c\n")
  end

  it 'schedules full and differential backups as vcap' do
    r = render('pgbackrest', 'bin/pre-start', props, links: [])
    expect(r).to include('/etc/cron.d/pgbackrest',
                         '0 1 * * 0 vcap /var/vcap/jobs/pgbackrest/bin/backup full',
                         '0 1 * * 1-6 vcap /var/vcap/jobs/pgbackrest/bin/backup diff')
    expect(bash_ok?(r)).to be(true)
  end

  # Patroni's post-bootstrap creates the stanza; a post-start here waited
  # for a leader that a new cluster does not have yet.
  it 'has no post-start' do
    spec = YAML.safe_load(File.read(File.expand_path('../jobs/pgbackrest/spec', __dir__)))
    expect(spec['templates'].values).not_to include('bin/post-start')
  end

  # Runs bin/backup with a stub curl (the leader check) and a stub wrapper.
  context 'bin/backup' do
    around do |example|
      Dir.mktmpdir do |dir|
        @dir = dir
        example.run
      end
    end

    def backup(code)
      File.write(File.join(@dir, 'curl'), "#!/bin/bash\necho -n #{code}\n")
      File.write(File.join(@dir, 'wrapper'), "#!/bin/bash\necho \"$*\" >> #{@dir}/calls\n")
      FileUtils.chmod(0o755, [File.join(@dir, 'curl'), File.join(@dir, 'wrapper')])
      script = render('pgbackrest', 'bin/backup', props, links: [])
                 .gsub('/var/vcap/jobs/pgbackrest/bin/pgbackrest', File.join(@dir, 'wrapper'))
      _, err, st = Open3.capture3({ 'PATH' => "#{@dir}:#{ENV['PATH']}" }, 'bash', '-c', script + "\n", 'backup', 'full')
      raise err unless st.success?
      f = File.join(@dir, 'calls')
      File.exist?(f) ? File.read(f).lines.map(&:strip) : []
    end

    it 'does nothing on a replica' do
      expect(backup(503)).to eq([])
    end

    it 'backs up on the leader' do
      expect(backup(200)).to eq(['stanza-create', 'backup --type=full'])
    end
  end

  it 'provides the link Patroni looks for' do
    spec = YAML.safe_load(File.read(File.join(ForgeSpec::ROOT, 'jobs/pgbackrest/spec')))
    expect(spec['provides']).to eq([{ 'name' => 'pgbackrest', 'type' => 'pgbackrest' }])
  end
end
