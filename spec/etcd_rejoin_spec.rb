require_relative 'spec_helper'
require 'tmpdir'
require 'fileutils'

# Runs the rendered etcd pre-start with /var/vcap moved to a temporary
# directory and a stub etcdctl, then reads the config it wrote and the
# etcdctl calls it made.
describe 'etcd pre-start' do
  around do |example|
    Dir.mktmpdir do |dir|
      @vcap = dir
      FileUtils.mkdir_p(File.join(dir, 'jobs/etcd/config'))
      FileUtils.mkdir_p(File.join(dir, 'packages/etcd/bin'))
      File.write(File.join(dir, 'jobs/etcd/config/etcd.conf.yml'),
                 render('etcd', 'config/etcd.conf.yml', { 'tls' => ForgeSpec::TLS }))
      stub = File.join(dir, 'packages/etcd/bin/etcdctl')
      File.write(stub, <<~SH)
        #!/bin/bash
        echo "$*" >> "#{dir}/calls"
        case " $* " in
          *" member list "*) [ -f "#{dir}/members" ] || exit 1; cat "#{dir}/members" ;;
        esac
      SH
      FileUtils.chmod(0o755, stub)
      example.run
    end
  end

  # Node 1 (10.0.0.12) of three.
  let(:me) { 'https://10.0.0.12:2380' }

  def members(*lines)
    File.write(File.join(@vcap, 'members'), lines.map { |l| "#{l}\n" }.join)
  end

  def data(present)
    d = File.join(@vcap, 'store/etcd/data')
    FileUtils.mkdir_p(d)
    File.write(File.join(d, 'member'), '') if present
  end

  def run
    script = render('etcd', 'bin/pre-start', { 'tls' => ForgeSpec::TLS })
                 .gsub('/var/vcap', @vcap).gsub(/^chown /, ': chown ')
    _, err, status = Open3.capture3('bash', '-c', script)
    raise "pre-start failed: #{err}" unless status.success?
    YAML.safe_load(File.read(File.join(@vcap, 'data/etcd/etcd.conf.yml')))['initial-cluster-state']
  end

  def calls
    f = File.join(@vcap, 'calls')
    File.exist?(f) ? File.read(f).lines.map { |l| l.sub(/ --cacert.*/m, '').strip } : []
  end

  def ops
    File.exist?(File.join(@vcap, 'calls')) ? File.read(File.join(@vcap, 'calls')).lines.map { |l| l[/member \w+.*/].to_s.strip } : []
  end

  it 'asks only the other members' do
    data(false)
    run
    expect(calls.first).to eq('--endpoints=https://10.0.0.11:2379,https://10.0.0.13:2379')
  end

  it 'starts as is when the data dir has data' do
    data(true)
    expect(run).to eq('new')
    expect(calls).to eq([])
  end

  it 'starts a new cluster when the others have no quorum' do
    data(false)
    expect(run).to eq('new')
    expect(ops).to eq(['member list -w simple'])
  end

  it 'joins the first start when its entry has never started' do
    data(false)
    members('a1, started, etcd-0, https://10.0.0.11:2380, https://10.0.0.11:2379, false',
            "b2, unstarted, , #{me}, , false",
            'c3, started, etcd-2, https://10.0.0.13:2380, https://10.0.0.13:2379, false')
    expect(run).to eq('new')
    expect(ops).to eq(['member list -w simple'])
  end

  it 'removes and adds itself again after losing its data' do
    data(false)
    members('a1, started, etcd-0, https://10.0.0.11:2380, https://10.0.0.11:2379, false',
            "b2, started, etcd-1, #{me}, https://10.0.0.12:2379, false",
            'c3, started, etcd-2, https://10.0.0.13:2380, https://10.0.0.13:2379, false')
    expect(run).to eq('existing')
    expect(ops).to eq(['member list -w simple', 'member remove b2', "member add etcd-1 --peer-urls=#{me}"])
  end

  it 'adds itself when it is not listed' do
    data(false)
    members('a1, started, etcd-0, https://10.0.0.11:2380, https://10.0.0.11:2379, false',
            'c3, started, etcd-2, https://10.0.0.13:2380, https://10.0.0.13:2379, false')
    expect(run).to eq('existing')
    expect(ops).to eq(['member list -w simple', "member add etcd-1 --peer-urls=#{me}"])
  end

  it 'finishes a rejoin it started' do
    data(false)
    FileUtils.mkdir_p(File.join(@vcap, 'data/etcd'))
    File.write(File.join(@vcap, 'data/etcd/rejoining'), '')
    members('a1, started, etcd-0, https://10.0.0.11:2380, https://10.0.0.11:2379, false',
            "b2, unstarted, , #{me}, , false")
    expect(run).to eq('existing')
    expect(ops).to eq(['member list -w simple'])
  end

  it 'forgets the rejoin once the data dir has data' do
    data(true)
    FileUtils.mkdir_p(File.join(@vcap, 'data/etcd'))
    File.write(File.join(@vcap, 'data/etcd/rejoining'), '')
    run
    expect(File.exist?(File.join(@vcap, 'data/etcd/rejoining'))).to be(false)
  end

  it 'has no member checks with one member' do
    script = release.job('etcd').template('bin/pre-start')
                    .render({ 'tls' => ForgeSpec::TLS }, consumes: [etcd_link(['10.0.0.11'])],
                            spec: ForgeSpec::T::InstanceSpec.new(address: '10.0.0.11', index: 0))
    expect(script).not_to include('member list')
    expect(bash_ok?(script)).to be(true)
  end

  it 'runs etcd with the written config' do
    args = yaml('etcd', 'config/bpm.yml', { 'tls' => ForgeSpec::TLS })['processes'][0]['args']
    expect(args).to eq(['--config-file', '/var/vcap/data/etcd/etcd.conf.yml'])
  end
end
