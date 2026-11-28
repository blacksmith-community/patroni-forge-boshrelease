# Renders every job template with sample properties and links, then checks
# YAML parses, shell scripts pass `bash -n`, and the property variants
# (deb/src, bpm on/off, watchdog modes incl. an unquoted YAML off) behave.
# Usage: ruby spec/render_check.rb [out_dir]
require 'bosh/template/test'
require 'yaml'
require 'erb'
require 'fileutils'
require 'open3'

T = Bosh::Template::Test
ROOT = File.expand_path('..', __dir__)
REL = T::ReleaseDir.new(ROOT)
OUT = ARGV[0] || '/tmp/patroni-spike-render'
IPS = %w[10.0.0.11 10.0.0.12 10.0.0.13]
FAILS = []

def check(what)
  ok = yield
  FAILS << what unless ok
  puts "#{ok ? 'ok  ' : 'FAIL'} #{what}"
rescue => e
  FAILS << what
  puts "FAIL #{what}: #{e.class}: #{e.message}"
end

def etcd_link
  T::Link.new(name: 'etcd', properties: { 'client_port' => 2379 },
              instances: IPS.each_with_index.map { |a, i| T::LinkInstance.new(address: a, index: i) })
end

# Placeholders: the templates copy these through unchanged.
TLS = { 'ca' => 'CA-PLACEHOLDER', 'certificate' => 'CERT-PLACEHOLDER', 'private_key' => 'KEY-PLACEHOLDER' }
PW = 'TESTPW'
PATRONI = { 'superuser' => { 'password' => PW }, 'replication' => { 'password' => PW },
            'rewind' => { 'password' => PW }, 'api' => { 'password' => PW }, 'tls' => TLS }

def render(job, tpl, props, index: 1)
  REL.job(job).template(tpl).render(props, consumes: [etcd_link],
                                    spec: T::InstanceSpec.new(address: IPS[index], index: index, id: "id-#{index}"))
end

def save(name, text)
  FileUtils.mkdir_p(OUT)
  File.write(File.join(OUT, name), text)
  text
end

def bash_ok(text)
  _, err, st = Open3.capture3('bash', '-n', stdin_data: text)
  puts err unless st.success?
  st.success?
end

# The director renders the monit file as ERB with p(); emulate that.
def monit(job, props)
  src = File.read(File.join(ROOT, 'jobs', job, 'monit'))
  ctx = Object.new
  ctx.define_singleton_method(:p) { |k| props.fetch(k) }
  ERB.new(src, trim_mode: '-').result(ctx.instance_eval { binding })
end

# etcd
check('etcd config parses, 3 members, own URLs') do
  c = YAML.safe_load(save('etcd.conf.yml', render('etcd', 'config/etcd.conf.yml', { 'tls' => TLS })))
  c['name'] == 'etcd-1' && c['initial-cluster'].split(',').size == 3 &&
    c['listen-client-urls'] == 'https://10.0.0.12:2379' && c['client-transport-security']['client-cert-auth']
end
check('etcd bpm.yml parses') { YAML.safe_load(render('etcd', 'config/bpm.yml', { 'tls' => TLS }))['processes'][0]['name'] == 'etcd' }
check('etcdctl wrapper is valid bash') { bash_ok(save('etcdctl', render('etcd', 'bin/etcdctl', { 'tls' => TLS }))) }

# patroni.yml variants
check('patroni.yml deb: bin_dir, etcd3 hosts, hba per peer') do
  c = YAML.safe_load(save('patroni-deb.yml', render('patroni', 'config/patroni.yml', PATRONI)))
  c['name'] == 'pg-1' &&
    c['postgresql']['bin_dir'] == '/var/vcap/packages/postgresql-18-deb/usr/lib/postgresql/18/bin' &&
    c['etcd3']['hosts'] == IPS.map { |a| "#{a}:2379" } &&
    c['postgresql']['pg_hba'].count { |l| l.start_with?('hostssl replication') } == 4 &&
    c['postgresql']['pg_hba'].include?('hostssl replication replicator 127.0.0.1/32 scram-sha-256') &&
    c['watchdog']['mode'] == 'required' && c['bootstrap']['dcs']['synchronous_mode'] == true &&
    c['restapi']['connect_address'] == '10.0.0.12:8008'
end
check('patroni.yml src: bin_dir') do
  YAML.safe_load(render('patroni', 'config/patroni.yml', PATRONI.merge('postgres_package' => 'src')))['postgresql']['bin_dir'] ==
    '/var/vcap/packages/postgresql-18-src/bin'
end
check('patroni.yml rejects an unknown package') do
  render('patroni', 'config/patroni.yml', PATRONI.merge('postgres_package' => 'apt'))
  false
rescue RuntimeError => e
  e.message.include?('deb or src')
end
check('unquoted YAML off (false) means watchdog off') do
  props = PATRONI.merge('watchdog_mode' => false)
  c = YAML.safe_load(render('patroni', 'config/patroni.yml', props))
  b = YAML.safe_load(render('patroni', 'config/bpm.yml', props))
  c['watchdog']['mode'] == 'off' && !b['processes'][0].key?('unsafe') &&
    !render('patroni', 'bin/pre-start', props).include?('softdog')
end
check('password with quotes and colon stays one YAML string') do
  odd = %q(a"b:c'd #e)
  c = YAML.safe_load(render('patroni', 'config/patroni.yml', PATRONI.merge('superuser' => { 'password' => odd })))
  c['postgresql']['authentication']['superuser']['password'] == odd
end

# scripts
%w[bin/patroni-run bin/patronictl bin/ctl bin/pre-start bin/drain].each do |t|
  check("#{t} is valid bash") { bash_ok(save(File.basename(t), render('patroni', t, PATRONI))) }
end
check('pre-start required: fails without /dev/watchdog') { render('patroni', 'bin/pre-start', PATRONI).include?('exit 1') }
check('pre-start: watchdog comes back on every boot') do
  r = render('patroni', 'bin/pre-start', PATRONI)
  r.include?('ExecStart=/sbin/modprobe softdog') && r.include?('systemctl enable') && r.include?('/etc/udev/rules.d/') && r.include?('OWNER="vcap"') && r.include?("\nsync\n")
end
check('pre-start automatic: no exit 1') { !render('patroni', 'bin/pre-start', PATRONI.merge('watchdog_mode' => 'automatic')).include?('exit 1') }
check('bpm.yml with watchdog: unprivileged, /dev/watchdog mounted as is, socket dir') do
  p0 = YAML.safe_load(render('patroni', 'config/bpm.yml', PATRONI))['processes'][0]
  v = p0['unsafe']['unrestricted_volumes'][0]
  !p0['unsafe'].key?('privileged') && v['path'] == '/dev/watchdog' && v['mount_only'] == true &&
    p0['additional_volumes'][0]['path'] == '/var/vcap/sys/run/patroni'
end
check('drain switches over from its own name') { render('patroni', 'bin/drain', PATRONI).include?('{"leader":"pg-1"}') }
check('monit use_bpm=true starts through bpm') { monit('patroni', 'use_bpm' => true).include?('bpm start patroni') }
check('monit use_bpm=false starts through ctl') { monit('patroni', 'use_bpm' => false).include?('patroni/bin/ctl start') }

puts "\nrendered files in #{OUT}"
puts FAILS.empty? ? 'ALL OK' : "#{FAILS.size} FAILED"
exit(FAILS.empty? ? 0 : 1)
