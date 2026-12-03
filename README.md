# patroni-forge

A Blacksmith forge for PostgreSQL 18 with high availability: Patroni
4.1.5, etcd 3.5.35 and HAProxy (from haproxy-boshrelease) on
ubuntu-noble or ubuntu-resolute, with backups and WAL archiving by
pgBackRest 2.60.1. The release carries its own packages and jobs, and a
plans job that gives Blacksmith its service plans. It also deploys with
plain `bosh deploy` (see Deployment).

## Plans

The plans job `patroni-blacksmith-plans` offers two plan types:

| Type | VMs | Shape |
|---|---|---|
| `standalone` | 1 | PostgreSQL under Patroni with a one-member etcd; no watchdog, no replication. Clients connect on 5432. |
| `cluster` | 3 | etcd, Patroni and HAProxy on each VM. HAProxy takes 5432 and forwards to the leader's PostgreSQL on 5433. Synchronous replication (strict per plan), the watchdog required, failsafe mode on. |

A plan's `users` key picks the login roles the instance gets:

- `admin` (the default): an `admin` role with `CREATEDB CREATEROLE`, not a
  superuser, and `createrole_self_grant = 'set, inherit'` so the roles it
  creates can own databases. A binding returns `host`, `port`, `name`,
  `username`, `password`, `uri` and `ca_certificate`.
- `vulnscan`: vulnscan's database `vulnscan`, owned by `vulnscan_migrate`,
  and the login roles `vulnscan_core`, `vulnscan_read`, `vulnscan_trivy`
  and `vulnscan_grype`, as vulnscan's `docs/sql/postgres-users.sql` makes
  them. No admin role exists. A binding returns the five DSNs under the
  file names vulnscan reads (`migrate.dsn`, `core.dsn`, `read.dsn`,
  `trivy.dsn`, `grype.dsn`), with `ca_certificate`.

Clients always connect with TLS. PostgreSQL's certificate comes from
Blacksmith's services CA and carries the nodes' BOSH DNS names, so
`sslmode=verify-full` works against the binding host. etcd and Patroni
use a CA of their own per instance.

When the plans job is given an S3-compatible bucket (`pgbackrest.s3`),
each instance keeps its backups and WAL archive under its own path in it,
encrypted with a passphrase kept in Blacksmith's vault. Full backups run
weekly and differential ones daily, on the leader only. Without a bucket
there are no backups and no WAL archive.

The job's spec lists every plan key and property.

## Release

- Packages: `postgresql-18-deb` (Percona Server for PostgreSQL 18.7.1 from
  its noble or resolute .debs, relocated), `postgresql-18-src` (upstream
  18.7 from source), `python-3.12` (bosh-package-python-release's package,
  built from source with a GCC 15 fix for libffi), `patroni` (pre-built
  wheels), `etcd` (upstream binaries), `pgbackrest` (Percona's .deb,
  relocated).
- Jobs: `etcd` (one member per VM, TLS with client certificates; a member
  that lost its data rejoins by itself), `patroni` (supervises PostgreSQL;
  `postgres_package` picks deb or src, `watchdog_mode`
  off/automatic/required, `users` admin or vulnscan), `pgbackrest`
  (repository, WAL archive, scheduled backups), `patroni-blacksmith-plans`.

## Deployment

`manifests/patroni.yml` deploys a three-node cluster with plain `bosh
deploy`, with a vars file like `manifests/vars-example.yml`; ops files
`patroni-bpm.yml`, `postgres-src.yml`, `stemcell-resolute.yml`,
`watchdog-off.yml`. Clients connect to port 5432 on any node; HAProxy
forwards to the leader's PostgreSQL on 5433. The Patroni scope and the
etcd cluster token default to the deployment name.

`make test` renders the templates and checks them; `make dev` builds the
tarball. Blobs live in a local blobstore (`.blobstore/`, not in git).
