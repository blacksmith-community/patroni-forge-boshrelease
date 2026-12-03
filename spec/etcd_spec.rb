require_relative 'spec_helper'

describe 'etcd job' do
  let(:props) { { 'tls' => ForgeSpec::TLS } }

  it 'lists every member and listens on its own address' do
    c = yaml('etcd', 'config/etcd.conf.yml', props)
    expect(c['name']).to eq('etcd-1')
    expect(c['initial-cluster'].split(',').size).to eq(3)
    expect(c['listen-client-urls']).to eq('https://10.0.0.12:2379')
    expect(c['client-transport-security']['client-cert-auth']).to be(true)
  end

  # etcd listens on an IP and hands out the names its certificate carries.
  it 'listens on the IP and advertises the BOSH DNS name' do
    c = yaml('etcd', 'config/etcd.conf.yml', props, dns: true)
    expect(c['listen-client-urls']).to eq('https://10.0.0.12:2379')
    expect(c['listen-peer-urls']).to eq('https://10.0.0.12:2380')
    expect(c['advertise-client-urls']).to eq('https://id-1.pg.net.pg-deployment.bosh:2379')
    expect(c['initial-advertise-peer-urls']).to eq('https://id-1.pg.net.pg-deployment.bosh:2380')
    expect(c['initial-cluster']).to eq(ForgeSpec::DNS.each_with_index.map { |d, i| "etcd-#{i}=https://#{d}:2380" }.join(','))
  end

  it 'names the cluster token after the deployment' do
    expect(yaml('etcd', 'config/etcd.conf.yml', props)['initial-cluster-token']).to eq('pg-deployment')
  end

  it 'runs under bpm' do
    expect(yaml('etcd', 'config/bpm.yml', props)['processes'][0]['name']).to eq('etcd')
  end

  # bpm mounts /var/vcap/data/<job> only with ephemeral_disk, and the config
  # pre-start writes lives there.
  it 'mounts the data directory its config file lives in' do
    proc = yaml('etcd', 'config/bpm.yml', props)['processes'][0]
    expect(proc['args']).to include('/var/vcap/data/etcd/etcd.conf.yml')
    expect(proc['ephemeral_disk']).to be(true)
  end

  it 'has a valid etcdctl wrapper' do
    expect(bash_ok?(render('etcd', 'bin/etcdctl', props))).to be(true)
  end
end
