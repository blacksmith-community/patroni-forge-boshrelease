# patroni-forge

BOSH release for PostgreSQL 18 high availability, started as a spike:
Patroni 4.1.5 + etcd 3.5.35 + HAProxy (from haproxy-boshrelease) on
ubuntu-noble or ubuntu-resolute, three VMs. Not for production; nothing here ships as is.

- Packages: `postgresql-18-deb` (Percona Server for PostgreSQL 18.7.1
  from its noble or resolute .debs, relocated), `postgresql-18-src` (upstream 18.7
  from source), `python-3.12` (bosh-package-python-release's package, built from
  source with a GCC 15 fix for libffi),
  `patroni` (pre-built wheels), `etcd` (upstream binaries).
- Jobs: `etcd` (one member per VM, TLS with client certificates),
  `patroni` (supervises PostgreSQL; `postgres_package` picks deb or src,
  `use_bpm` picks bpm or plain monit, `watchdog_mode` off/automatic/required).
- Deployment: `manifests/patroni-spike.yml` with a vars file like
  `manifests/vars-example.yml`; ops files `patroni-bpm.yml`, `postgres-src.yml`,
  `stemcell-resolute.yml`, `watchdog-off.yml`. Clients connect to port 5000 on any node.
  The deployment, its network and the Patroni/etcd scope keep the spike's
  name, `patroni-spike`.

`make test` renders the templates and checks them; `make dev` builds the tarball.
Blobs live in a local blobstore (`.blobstore/`, not in git).
