# hindsight

Self-hosted [Hindsight](https://github.com/hindsightai/hindsight): long-term
memory for agents (omp, Claude Code) with an API, MCP and a UI. It runs on
single-node k3s: Postgres with pgvector, the API with its own ONNX embedding
and reranker models, the Control Plane (UI), an nginx edge with Let's Encrypt
and a nightly backup. Clients connect straight to the host's public address
over HTTPS, each with its own token.

This repository holds everything at the application level: the API image,
manifest templates, the deploy script, backup, metric alerts and docs. The
host and the platform stay in `gistrec-cloud/infra`: k3s, DNS, backup
storage, availability probes and netdata metric collection.

Does memory pay off? An A/B on 60 questions about past work: with Hindsight
the agent spends 46% less budget, makes 61% fewer model calls and 72% fewer
tool calls, with no loss of accuracy. See
[docs/memory-ab.md](docs/memory-ab.md).

## Architecture

```
client ──HTTPS──► edge-address:443 ──► hindsight-edge ──► hindsight-api ──► hindsight-postgres
 Bearer <client token>      nginx: token → client name,     │ ONNX embedding and rerank in process
                            Authorization := shared key     └──► LLM API (Anthropic)
browser ──HTTPS──► edge-address:443 ──► edge (basic-auth) ──► hindsight-cp ──► hindsight-api
netdata ──mesh──► mesh-address:31888 (API hostPort: /health/ready, /metrics)
```

- Manifests live in the k3s auto-deploy directory
  (`/var/lib/rancher/k3s/server/manifests/`), so no kubeconfig is needed. k3s
  applies them on every change and on every start.
- Ports are published through `hostPort` with `hostIP`: the edge on `:80/:443`
  of the public address, the API on `:31888` of the mesh address. NodePort is
  not used.
- The edge identifies the client by its token and passes the shared tenant key
  to the API; clients never get that key. Revoking a client restarts only the
  edge.
- lego issues and renews certificates over HTTP-01. nginx reads them on every
  handshake, so no reload is needed.

Details (in Russian): [docs/architecture.md](docs/architecture.md).

| Directory | Contents |
|---|---|
| `docker/hindsight-api/` | API image: slim 1.3.1, ONNX Runtime, baked-in models ([model choice](docs/models.md), in Russian) |
| `k8s/` | Jinja templates: Namespace, PriorityClass, StorageClass, Secret, Postgres, API, CP, edge, NetworkPolicy |
| `host/` | host backup: script, systemd service and timer, env |
| `deploy/` | `deploy.sh`, `render.py`, `check.py`, `config.yaml`, secret references in `secrets.tpl.json` |
| `ops/netdata/health.d/` | API metric alerts (included from infra) |
| `docs/` | operations, clients, migration from Cloud, models (in Russian); [omp memory A/B](docs/memory-ab.md) |

## Quick start

You need `ssh` access to the host with `sudo -n` (the `host` alias in
`deploy/config.yaml`), the 1Password CLI (`op`), `python3` with `jinja2` and
`PyYAML`, and `curl`.

```bash
# Check the render without secrets and without the host
deploy/deploy.sh --dry-run --secrets-file deploy/fixtures/secrets.json --local deploy/fixtures/local.yaml

# Deploy: secrets from 1Password, manifests and the backup timer to the host
deploy/deploy.sh
```

`.github/workflows/image.yml` publishes the API image to
`ghcr.io/gistrec-cloud/hindsight-api-onnx`. The first version of the package
was published from infra, so it is private and linked to
`gistrec-cloud/infra`. Before the first build from here, **once, by hand**, in
Package settings: under Manage Actions access give `gistrec-cloud/hindsight`
the Write role and switch visibility to Public (otherwise k3s can't pull the
image without an imagePullSecret). After the first build, the new digest goes
into `api_image` here.

`deploy/init-1password.sh` creates the 1Password items the deploy reads.

The first deploy (1Password, image, DNS, staging certificates) is described in
[docs/operations.md](docs/operations.md#первый-деплой). Connecting clients is
covered in [docs/clients.md](docs/clients.md), moving a bank from Hindsight
Cloud in [docs/migration-from-cloud.md](docs/migration-from-cloud.md). All
three are in Russian.

## License

MIT
