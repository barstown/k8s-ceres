# Ascender

## Overview

[Ascender](https://github.com/ctrliq/ascender) is CIQ's fork of AWX. One
HelmRelease, `ascender`, installs the
[ascender-operator](https://github.com/ctrliq/ascender-operator) chart and,
through the chart's `extraDeploy` value, the `Ascender` resource the operator
deploys. The database is a CNPG cluster from `kubernetes/components/cnpg`, on
PostgreSQL 19.

## Versions

The chart version is the only pin. Each operator image deploys the Ascender
release of the same number (`DEFAULT_AWX_VERSION` in the image), and
`auto_upgrade` defaults to true, so a chart bump upgrades Ascender too. CIQ
requires the two to match.

Do not set `image` or `image_version` in the `Ascender` spec. The Go operator
refuses an `image_version` below 26.0.0, so a pin would hold the deployment on
the Python containers.

## Upgrading to Ascender 26 (Go)

Ascender 26.0.0 replaces the Python application with two Go images,
`ascender-web` and `ascender-task`. The operator upgrades an existing
deployment in place: same `Ascender` resource, same names, same database.
Source, until it is released:
[ascender-operator#78](https://github.com/ctrliq/ascender-operator/pull/78)
and its `docs/upgrade/python-to-go.md`.

### Before merging the chart bump

1. Read the 26.0.0 release notes for Ascender and the operator, and
   `docs/upgrade/python-to-go.md` at that tag. Check this list against them.
2. Check that PostgreSQL 19 is supported. If not, move the cluster back to 18
   first by deleting `ascender/app/cluster-patch.yaml`.
3. Confirm the database is at the last Python migration,
   `0233_job_monitor_lease`. The Go images refuse any other level. 25.7.3
   ships it.

    ```bash
    kubectl -n ascender exec deploy/ascender-task -c ascender-task -- \
      ascender-manage showmigrations main | tail -n 1   # [X] 0233_job_monitor_lease
    ```

4. Check the `Ascender` spec in `ascender/app/helmrelease.yaml`:
    - No `image` or `image_version`. A Python pin is refused.
    - No `ingress_path` other than `/`, and no `api_urlpattern_prefix`. Both
      are refused.
    - Drop `csrf_cookie_secure`. It is ignored, and `session_cookie_secure`
      covers both cookies.
    - Drop the `CSRF_TRUSTED_ORIGINS` entry in `extra_settings`. The Go
      version skips Django settings, with a line in the logs.
      `ASCENDER_URL_BASE` still applies.
    - Check that the release notes still support `LOG_AGGREGATOR_TYPE`
      `splunk` over HTTP. The rsyslog sidecar is gone, and the web and task
      containers ship logs themselves.
5. Pick a quiet time. Jobs running at the cutover are lost, and everyone
   signs in again once.
6. Take a backup through the barman plugin and wait for it to complete:

    ```yaml
    apiVersion: postgresql.cnpg.io/v1
    kind: Backup
    metadata:
        name: ascender-postgres-pre-26
        namespace: ascender
    spec:
        cluster:
            name: ascender-postgres
        method: plugin
        pluginConfiguration:
            name: barman-cloud.cloudnative-pg.io
    ```

    ```bash
    kubectl get backup -n ascender ascender-postgres-pre-26 -w   # phase: completed
    ```

### During the upgrade

Merge the chart bump. The operator then:

1. runs the migration Job while the Python pods keep serving. If the Job
   fails, nothing else changes; its log names the missing migrations.
2. scales the web and task Deployments to zero and waits for their pods to
   stop.
3. applies the new web and task Deployments.

```bash
kubectl -n ascender get ascender ascender -o jsonpath='{.status.conditions}'
kubectl -n ascender get jobs,pods
kubectl -n ascender logs deploy/ascender-operator-controller-manager -c ascender-manager -f
```

### After the upgrade

1. Sign in, then check that `/api/v2/ping/` reports 26.x.
2. Run a project sync and a job template. Project syncs now run in the task
   pod's receptor sidecar, and jobs still run in their own pods, so the
   `ascender-task` and `ascender-jobs` network policies should still match.
   Check Hubble for drops if either fails.
3. Look in the operator log for spec fields it now ignores, and remove them.
4. Check that job records still reach VictoriaLogs (see
   [External logging](#external-logging)). If not, look for drops from the
   web and task pods in Hubble; the `ascender-logging` policy selects them by
   `app.kubernetes.io/name`.

## External logging

Ascender's log aggregator sends structured records to VictoriaLogs (the
`vlsingle` in `victoria-metrics`) over its Splunk HEC endpoint. The
aggregator type is `splunk` because Ascender percent-encodes the query string
of the URL, so VictoriaLogs' `_msg_field` and `_time_field` parameters cannot
be passed that way. With the Splunk format, VictoriaLogs takes `_msg` from
`event.message` and `_time` from `time` by default, and keeps every other
field as `event.*`. `-splunk.streamFields` on `vlsingle` groups the records
into streams by `event.logger_name` and `event.host`.

Only the `activity_stream`, `job_events`, `system_tracking` and
`job_lifecycle` loggers are sent. The service logs (`ascender`) also go to
stdout, which vlagent already collects.

The settings come from `extra_settings`, so they are read-only on the
Logging settings page.

```logsql
_stream:{event.logger_name="ascender.analytics.job_lifecycle"}
event.logger_name:"ascender.analytics.job_events" event.job_id:"<id>"
```

## PostgreSQL maintenance

The Deployments are not labelled `app.ceres.io/depends-on-postgresql`: the
operator would scale them back up after `pg-apps down`. Scale the operator to
zero first, then the web and task Deployments, and reverse that afterwards.
