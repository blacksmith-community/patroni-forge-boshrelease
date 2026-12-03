require_relative 'spec_helper'
require 'tmpdir'
require 'fileutils'

# Runs the plan's init with a stub safe that knows which secrets exist.
describe 'patroni-blacksmith-plans plans/init' do
  let(:base) { { 'environment' => 'lab', 'bosh_env' => 'lab' } }
  let(:s3) { { 'pgbackrest' => { 's3' => { 'endpoint' => 'e', 'bucket' => 'b', 'key' => 'k', 'secret' => 's' } } } }

  def run(props, existing = [])
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, 'safe'), <<~SH)
        #!/bin/bash
        echo "$*" >> #{dir}/calls
        if [ "$1" = exists ]; then grep -qxF "$2" #{dir}/existing; fi
      SH
      FileUtils.chmod(0o755, File.join(dir, 'safe'))
      File.write(File.join(dir, 'existing'), existing.map { |e| "secret/i/#{e}\n" }.join)
      env = { 'PATH' => "#{dir}:#{ENV['PATH']}", 'CREDENTIALS' => 'secret/i' }
      _, err, st = Open3.capture3(env, 'bash', '-c', plan_render('plans/init', props))
      raise err unless st.success?
      File.read(File.join(dir, 'calls')).lines.map(&:strip).grep(/^gen /)
    end
  end

  it 'generates the admin and vulnscan passwords' do
    expect(run(base)).to eq(['gen secret/i/admin password'] +
                            %w[migrate core read trivy grype].map { |r| "gen secret/i/vulnscan/#{r} password" })
  end

  it 'keeps passwords that exist' do
    expect(run(base, %w[admin vulnscan/core])).not_to include('gen secret/i/admin password', 'gen secret/i/vulnscan/core password')
  end

  it 'generates the backup passphrase only with a repository' do
    expect(run(base.merge(s3))).to include('gen secret/i/pgbackrest cipher')
    expect(run(base)).not_to include('gen secret/i/pgbackrest cipher')
  end
end
