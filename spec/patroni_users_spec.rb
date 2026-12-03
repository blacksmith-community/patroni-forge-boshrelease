require_relative 'spec_helper'

describe 'patroni job login roles' do
  let(:base) { ForgeSpec::PATRONI }
  let(:vulnscan) do
    base.merge('users' => 'vulnscan',
               'vulnscan_passwords' => %w[migrate core read trivy grype].to_h { |r| [r, "pw-#{r}"] })
  end

  def sql(props)
    render('patroni', 'bin/post-bootstrap', props)
  end

  it 'runs post-bootstrap when the cluster is first initialized' do
    c = yaml('patroni', 'config/patroni.yml', base.merge('admin_password' => 'A'))
    expect(c['bootstrap']['post_bootstrap']).to eq('/var/vcap/jobs/patroni/bin/post-bootstrap')
  end

  context 'admin (the default)' do
    let(:props) { base.merge('admin_password' => %q(it's)) }

    it 'creates an admin role that can create databases and roles, not a superuser' do
      s = sql(props)
      expect(s).to include(%q(CREATE ROLE admin LOGIN CREATEDB CREATEROLE PASSWORD 'it''s';))
      expect(s).not_to include('SUPERUSER')
      expect(bash_ok?(s)).to be(true)
    end

    # So the roles admin creates can own databases.
    it 'grants the creator of a role membership in it' do
      expect(yaml('patroni', 'config/patroni.yml', props)['postgresql']['parameters'])
        .to include('createrole_self_grant' => 'set, inherit')
    end

    it 'needs the admin password' do
      expect { sql(base) }.to raise_error(/admin_password/)
    end
  end

  context 'vulnscan' do
    it "creates vulnscan's database and roles, as its docs/sql/postgres-users.sql does" do
      s = sql(vulnscan)
      %w[migrate core read trivy grype].each do |r|
        expect(s).to include("CREATE ROLE vulnscan_#{r} LOGIN PASSWORD 'pw-#{r}';")
      end
      expect(s).to include('CREATE DATABASE vulnscan OWNER vulnscan_migrate;', "\\connect vulnscan\n",
                           'REVOKE CREATE ON SCHEMA public FROM PUBLIC;')
      expect(bash_ok?(s)).to be(true)
    end

    it 'creates no admin role and no role that can create others' do
      s = sql(vulnscan)
      expect(s).not_to include('CREATEROLE', 'CREATEDB', 'role admin', 'ROLE admin')
      expect(yaml('patroni', 'config/patroni.yml', vulnscan)['postgresql']['parameters']).not_to have_key('createrole_self_grant')
    end

    it 'needs every password' do
      props = vulnscan.merge('vulnscan_passwords' => vulnscan['vulnscan_passwords'].except('read'))
      expect { sql(props) }.to raise_error(/vulnscan_passwords.read/)
    end
  end

  it 'refuses an unknown set of users' do
    expect { sql(base.merge('users' => 'everyone')) }.to raise_error(/admin or vulnscan/)
  end
end
