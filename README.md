# hindsight

Self-hosted [Hindsight](https://github.com/hindsightai/hindsight): long-term
memory for agents (omp, Claude Code) with an API, MCP and a UI. It runs on
single-node k3s. Clients connect straight to the host's public address over
HTTPS, each with its own token.

An A/B on 60 questions about past work ([docs/memory-ab.md](docs/memory-ab.md)):

| Metric | With Hindsight |
|---|---|
| Main-agent budget | 46% less |
| Model calls | 61% fewer |
| Tool calls | 72% fewer |
| Accuracy | no loss |

## Architecture

```mermaid
flowchart LR
    agent["Agents<br/>omp, Claude Code"]
    browser["Browser"]
    netdata["netdata"]

    subgraph k3s["k3s"]
        edge["hindsight-edge<br/>nginx + lego"]
        cp["hindsight-cp<br/>UI"]
        api["hindsight-api<br/>ONNX embedding and rerank"]
        pg[("hindsight-postgres<br/>pgvector")]
    end

    llm["LLM API<br/>Anthropic"]
    backup["hindsight-backup.timer<br/>on the host, nightly"]
    s3[("S3 Gcore")]

    agent -- "HTTPS :443<br/>client token" --> edge
    browser -- "HTTPS :443<br/>basic-auth" --> edge
    edge -- "shared tenant key" --> api
    edge --> cp
    cp --> api
    api --> pg
    api --> llm
    netdata -- "mesh :31888<br/>/health/ready, /metrics" --> api
    pg -. "pg_dump" .-> backup
    backup -. "age, rclone" .-> s3
```

| Decision | Effect |
|---|---|
| Manifests live in the k3s auto-deploy directory (`/var/lib/rancher/k3s/server/manifests/`) | no kubeconfig needed, k3s applies them on every change and on every start |
| Ports go through `hostPort` with `hostIP`, no NodePort | each port listens on its own address only: the edge on `:80/:443` of the public one, the API on `:31888` of the mesh one |
| The edge swaps the client token for the shared tenant key | clients never get the API key, revoking a client restarts only the edge |
| lego issues and renews certificates over HTTP-01, nginx reads them on every handshake | renewal without a reload |

Details (in Russian): [docs/architecture.md](docs/architecture.md).

## What lives where

| Repository | Layer | Contents |
|---|---|---|
| this one | application | API image, manifest templates, deploy script, backup, metric alerts, docs |
| `gistrec-cloud/infra` | host and platform | k3s, DNS, backup storage, availability probes, netdata metric collection |

| Directory | Contents |
|---|---|
| `docker/hindsight-api/` | API image: slim 1.3.1, ONNX Runtime, baked-in models |
| `k8s/` | Jinja templates: Namespace, PriorityClass, StorageClass, Secret, Postgres, API, CP, edge, NetworkPolicy |
| `host/` | host backup: script, systemd service and timer, env |
| `deploy/` | `deploy.sh`, `render.py`, `check.py`, `config.yaml`, secret references in `secrets.tpl.json` |
| `ops/netdata/health.d/` | API metric alerts (included from infra) |
| `docs/` | see [Docs](#docs) |

## Quick start

You need:

- `ssh` access to the host with `sudo -n` (the `host` alias in `deploy/config.yaml`);
- the 1Password CLI (`op`) with the items created by `deploy/init-1password.sh`;
- `python3` with `jinja2` and `PyYAML`;
- `curl`.

```bash
# Check the render without secrets and without the host
deploy/deploy.sh --dry-run --secrets-file deploy/fixtures/secrets.json --local deploy/fixtures/local.yaml

# Deploy: secrets from 1Password, manifests and the backup timer to the host
deploy/deploy.sh
```

## API image

`.github/workflows/image.yml` builds the image and publishes it to
`ghcr.io/gistrec-cloud/hindsight-api-onnx`.

The first version of the package was published from infra, so it is private
and linked to `gistrec-cloud/infra`. Before the first build from here,
**once, by hand**, in Package settings:

1. Manage Actions access: give `gistrec-cloud/hindsight` the Write role.
2. Visibility: Public. Otherwise k3s can't pull the image without an imagePullSecret.

After the first build, the new digest goes into `api_image` (`deploy/config.yaml`).

## Docs

| Document | Language | Contents |
|---|---|---|
| [memory-ab.md](docs/memory-ab.md) | English | A/B of omp with and without Hindsight on 60 questions |
| [architecture.md](docs/architecture.md) | Russian | manifests, port exposure, edge, resources, API image, configuration |
| [operations.md](docs/operations.md) | Russian | [first deploy](docs/operations.md#первый-деплой) (1Password, image, DNS, staging certificates), upgrades, rollback, key rotation, backup, monitoring |
| [clients.md](docs/clients.md) | Russian | connecting clients |
| [migration-from-cloud.md](docs/migration-from-cloud.md) | Russian | moving a bank from Hindsight Cloud |
| [models.md](docs/models.md) | Russian | embedding and reranker model choice |

## License

MIT
