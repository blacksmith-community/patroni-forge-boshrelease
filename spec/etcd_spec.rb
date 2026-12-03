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

  it 'names the cluster token after the deployment' do
    expect(yaml('etcd', 'config/etcd.conf.yml', props)['initial-cluster-token']).to eq('pg-deployment')
  end

  it 'runs under bpm' do
    expect(yaml('etcd', 'config/bpm.yml', props)['processes'][0]['name']).to eq('etcd')
  end

  it 'has a valid etcdctl wrapper' do
    expect(bash_ok?(render('etcd', 'bin/etcdctl', props))).to be(true)
  end
end
