# Operator runbook — MTU / TCP-MSS clamping defense-in-depth

**Scope:** verify and (if needed) roll back the 3-layer bidirectional
TCP-MSS clamping + WireGuard MTU alignment across the garuda-tunnel data path.
The values come from one site-level `mtu_policy`; what it is, what it governs
and how to change it: [mini-site README](../../examples/mini-site/README.md#site-mtumss-policy-mtu_policy).

**Audience:** operator on duty for the garuda-tunnel release.

**Cross-references:**
- Spec: `docs/superpowers/specs/2026-06-17-mtu-mss-clamping-defense-in-depth-design.md`
- Plan: `docs/superpowers/plans/2026-06-17-mtu-mss-clamping-defense-in-depth.md` (Task 8)
- Task 0 discovery: `docs/artifacts/2026-06-17-mtu-mss-task0-discovery.md` (gitignored)

> **Address policy (AGENTS.md):** this runbook uses only `example.net`,
> RFC5737 (`203.0.113.0/24`), RFC1918 (`192.168.88.0/24`, `10.0.24.0/24`,
> `172.30.0.0/24`) and CGNAT (`100.64.0.0/10`). The real hub address is written
> `<hub-endpoint>` and lives only in operator-private notes — never committed.
> Substitute a real large-object / QUIC test endpoint (`<large-object-url>`,
> `<quic-test-url>`) at verification time; do not commit one here.

---

## 1. Summary

Three layers of **bidirectional** transit-TCP MSS clamping, plus tunnel MTU
alignment, so no single missing or mis-sized hop can blackhole a TCP flow and
QUIC keeps working over a consistent MTU + transiting ICMP PTB.

The site is one k3s cluster over the host mesh: the hub↔edge paths carry no
WireGuard tunnel. The only garuda WireGuard tunnel is `wg-hub-ros` (hub ↔
RouterOS); each edge's egress is its own `border-router-<edge>` pod, pinned to
that edge node, with the same clamp as the hub `border-router`.

| Layer | Node(s) | Mechanism | Direction(s) |
|---|---|---|---|
| **WG pods** | `wg-hub-ros` (the only WG pod) | `postup.sh`: `oifname` clamp-to-pmtu (`rt mtu`) + `iifname` fixed MSS (`WG_FIXED_MSS`, chart-injected), gated on `WG_MSS_CLAMP_ENABLED`, in `table inet border_<iface>` | `oifname` = load-bearing return on the last WG hop; `iifname` = inbound-initiated defense |
| **firezone sidecar** | `firezone` (`wg-firezone`) | chart-owned `mss-clamp` sidecar; load-bearing Chain-B return clamp. Details: [Firezone MSS clamp runbook](https://github.com/garuda-tunnel/firezone/blob/main/docs/operations/operator-runbook-mss-clamp.md) | both |
| **ipt-server central** | `ipt-server` (`backbone`) | `table inet ipt_server_mss`, fixed MSS (`fixed_mss`) on `iifname`+`oifname backbone` | **forward only** (return is asymmetric — bypasses ipt-server, see §1 note) |
| **border-router** | `border-router` (hub) and `border-router-<edge>` per edge (`backbone`) | `egress-setup` init container installs `table inet border_mss`, fixed MSS on `iifname`+`oifname backbone`, gated on `BR_MSS_CLAMP_ENABLED` | both, every egress role (`border` and each edge) |
| **RouterOS** | RouterOS own tunnel `wg-hub-ros` (module); `wg_tik` only via operator CLI handoff (§4) | `change-mss new-mss=clamp-to-pmtu` mangle on `in-interface` + `out-interface` (PMTU per-flow) | bidirectional |

**Return-path fact (Task 0 DQ2 — ASYMMETRIC):** internet→client return traffic
does **not** traverse ipt-server. It routes via OSPF directly from the egress
border-router (`border-router-<edge>` on its edge node, or the hub
`border-router` for the `border` role) across `backbone` to the **last pod
facing the client**, where it is clamped on the tunnel interface. So the
load-bearing return clamp is:
- **Chain B (Firezone clients):** `firezone` `oifname wg-firezone`.
- **Chain A (RouterOS LAN clients):** `wg-hub-ros` `oifname wg-hub-ros`.

The ipt-server clamp is the **forward-direction** central defense layer; the
per-WG `iifname` rules cover inbound-initiated flows (defense-in-depth).

**MTU alignment:** the site's one MTU input is `host_mesh.underlay_mtu` (infra
unit; §6 derives every other MTU from it). The pod MTU is `infra_mesh.mtu - 60`
(Kube-OVN is given it explicitly: `kube_ovn.mtu`, garuda output `pod_mtu`) and
`local.mtu_policy = { site_mtu = pod_mtu - 60 }` in
`examples/mini-site/garuda/main.tf`: one WireGuard encapsulation below the pod
MTU, because the tunnel servers (`wg-hub-ros`, `wg-firezone`) run in pods.
Both sides of the `wg-hub-ros` tunnel (the pod and the
RouterOS interface) use the site `effective_mtu` (= `site_mtu`). The `border`
NAD bridge MTU is `effective_mtu` too (since #216). `wg-firezone` and the
client configs Firezone generates use `effective_mtu` too (firezone >= 6.0.0).
Since firezone 6.0.2 that holds for every device: unprivileged users always get the
site defaults (MTU, DNS, endpoint, AllowedIPs, keepalive), an admin's explicit device
MTU above `effective_mtu` (or an empty one) is refused by the database (SQLSTATE
23514), and existing devices with such an MTU are set to `effective_mtu` on deploy.

**Fixed MSS = `site_mtu - 40`** (1240 at 1280, ≥ QUIC's RFC 9000 1200-byte
floor), Firezone included.

---

## 2. Changing the site MTU

Change `host_mesh.underlay_mtu` in `infra/` — when the internet path between
the nodes is smaller, or before adding the first edge whose cloud NIC MTU is
below it (GCP 1460, YC 1500; the infra plan fails until it fits) — and apply
`infra/`, then `garuda/`. It changes every MTU of the site, so it is a planned
mesh change under [AR-0001](../decisions/AR-0001-host-mesh-maintenance.md):
move user traffic (the RouterOS LAN to the backup hub, see its distances) and
the controller's own egress off the site first. Nodes are reconfigured one by
one; until all of them carry the new MTU, OSPF refuses adjacencies across the
mismatch and the mesh splits, cutting a controller that egresses through the
site off the remaining nodes (seen on 2026-12-21, #232). The mesh MTU change is applied by the mesh
role, which then fails naming the link when the underlay does not carry
`mesh.mtu + 60` bytes with DF to a peer (a peer that answers no ping only gets
a warning). The Kube-OVN MTU reaches only pods created afterwards: **every
pod must be recreated** (a maintenance window — pods with different MTUs on
one network drop each other's full-size packets). The clamps are part of
every component version, so lowering the MTU needs no separate wave. Expect a
**brief PMTUD churn** as in-flight segments re-discover the path MTU; sessions
are not dropped (the WireGuard MTU of `wg-hub-ros` is per-side independent).
Verify with §3 afterwards.

---

## 3. Verification (run after each apply that changes the policy)

Run on the stand kubeconfig (hub). Repeat the egress checks through **every
egress role** — the hub `border` and each edge (`border-router-<edge>`, keyed by
the edge's k3s node name) — and in **both** directions.

### 3.1 Clamp rules are firing (nft counters)

```bash
# ipt-server central forward clamp (dedicated inet table):
sudo kubectl -n garuda exec deploy/ipt-server -c ipt-server -- nft list table inet ipt_server_mss
# the WG pod (oifname rt mtu + iifname fixed MSS); the only WG pod since the hub↔edge
# tunnels were replaced by the host mesh:
sudo kubectl -n garuda exec deploy/wg-hub-ros -c wg -- nft list table inet border_wg-hub-ros
# border-router backbone clamp, per egress role (egress-setup is an init container;
# nft state is not observable after it exits — verify via logs that the clamp was installed):
sudo kubectl -n garuda logs deploy/border-router     -c egress-setup | grep 'MSS clamp installed'
sudo kubectl -n garuda logs deploy/border-router-<edge> -c egress-setup | grep 'MSS clamp installed'
```
Confirm the `tcp option maxseg size set ...` rules are present and their packet
counters are non-zero on an active stand (run some TCP traffic first).

### 3.2 Observed MSS on a live session

```bash
# On an active TCP session through each egress (expect advmss at or below `fixed_mss`: 1240 at `site_mtu = 1280`, the same via Firezone):
ss -ti | grep -A1 ESTAB | grep -oE 'mss:[0-9]+|rcv_mss:[0-9]+|advmss:[0-9]+'
```

### 3.3 firezone sidecar

Verify the Chain-B return clamp and the readiness gate per the
[Firezone MSS clamp runbook](https://github.com/garuda-tunnel/firezone/blob/main/docs/operations/operator-runbook-mss-clamp.md).

### 3.4 ICMP PTB still transits (regression guard for PMTUD/QUIC)

```bash
# PMTU is discovered (ICMP type-3 code-4 / ICMPv6 PtB not dropped):
tracepath -n <large-object-url> 2>&1 | grep -i pmtu
```

### 3.5 Large-object HTTPS — no blackhole (both directions, every egress)

```bash
# Large download through each egress role (`border` and every edge). No hang, full size:
curl -s -o /dev/null -w 'code=%{http_code} dl=%{size_download} t=%{time_total}\n' \
  https://<large-object-url>
```
Run an inbound-initiated (upload / service-through-tunnel) flow too where
applicable, to exercise the `iifname` defense direction.

### 3.6 QUIC / HTTP3 through each egress

```bash
# QUIC works because all inner payloads >= 1200 floor (see §6); UDP is not clamped:
curl --http3 -s -o /dev/null -w '%{http_version} %{http_code}\n' https://<quic-test-url>
```

### 3.7 DF path-MTU probe from a client

```bash
# From a wg-client, DF probe toward an RFC5737 target — confirms path MTU, no fragmentation needed:
ping -M do -s 1400 -c 3 203.0.113.1 || true   # expect "message too long" then PMTUD settles lower
tracepath -n 203.0.113.1
```

---

## 4. wg_tik operator handoff (RESIDUAL RISK)

The RouterOS client tunnel `wg_tik` (MTU 1280) is **not owned** by the wireguard
RouterOS module (Task 0 DQ5 — operator-provisioned). **By design, the module
clamps only the tunnel it owns (`wg-hub-ros`) and manages no foreign / operator
-managed interfaces** — there is **no** declarative module option for `wg_tik`.
Clamping it is therefore a pure operator handoff: apply the bidirectional clamp
by hand on the RouterOS device.

**Manual RouterOS CLI** — the only way to clamp `wg_tik`:

```
/ip firewall mangle add chain=forward action=change-mss new-mss=clamp-to-pmtu passthrough=yes protocol=tcp tcp-flags=syn out-interface=wg_tik comment=garuda-wg_tik-out
/ip firewall mangle add chain=forward action=change-mss new-mss=clamp-to-pmtu passthrough=yes protocol=tcp tcp-flags=syn in-interface=wg_tik comment=garuda-wg_tik-in
```

> **If the operator does not apply this snippet, `wg_tik` clients fall back to
> PMTUD/ICMP only — RESIDUAL RISK.** This is a conscious decision: the module
> does not manage interfaces it does not own. Record the decision (clamped by
> hand vs deferred) in the sub-project completeness report (AC5).

---

## 5. Rollback

Per-layer off-switches (pick the smallest action that unblocks):

| Layer | Off-switch |
|---|---|
| ipt-server | `mtu_policy.mss_clamp_enabled = false` |
| border-router | `mtu_policy.mss_clamp_enabled = false` |
| firezone | See the [Firezone MSS clamp runbook](https://github.com/garuda-tunnel/firezone/blob/main/docs/operations/operator-runbook-mss-clamp.md) |
| wireguard postup | `mtu_policy.mss_clamp_enabled = false` disables the `iifname` fixed-MSS rule; the `oifname` route-PMTU clamp is always present |
| RouterOS `wg_tik` | delete the manually-added mangle rules (`/ip firewall mangle remove [find comment~"garuda-wg_tik"]`) |
| MTU alignment | revert `host_mesh.underlay_mtu` in `infra/` to the prior value, apply `infra/` then `garuda/`, recreate every pod (§2): `site_mtu` is derived from `infra_mesh.mtu`, the one object that feeds the wireguard, RouterOS and `border` NAD values |

**Full revert:** downgrade the chart/module via the stand pin (point the pin
back to the pre-clamp chart/module version and `terragrunt apply`). This reverts
all layers atomically for that node.

---

## 6. MTU layers and QUIC math

One MTU input per site, `host_mesh.underlay_mtu` (infra unit; default 1500,
the internet path between the nodes), one 60-byte encapsulation per layer,
IPv4 everywhere:

| Layer | MTU | Encapsulation below it (one per layer, 60 is subtracted per step) |
|---|---|---|
| Underlay `U` = `underlay_mtu`, at most the NIC MTU of every edge cloud (the plan fails otherwise) | 1460 with a GCP edge (GCP 1460, YC 1500; the Proxmox hub reaches the internet at 1500), else up to 1500 | — |
| Host mesh (`mesh0`, every `wg-*` link) = `infra_mesh.mtu` | `U − 60` = 1400 / 1440 | WireGuard over IPv4: IP 20 + UDP 8 + WireGuard 32 = 60 |
| Pods (Kube-OVN `--mtu`: pods, `ovn0`, the join subnet) = garuda output `pod_mtu` | `mesh − 60` = 1340 / 1380 | Geneve over IPv4: IP 20 + UDP 8 + Geneve 8 + OVN option 8 + inner Ethernet 14 = 58 (rounded to 60) |
| Clients' tunnel `mtu_policy.site_mtu` (every `fixed_mss` = `site_mtu − 40`, the `border` NAD/bridge MTU) | `pod − 60` = 1280 / 1320 | the tunnel servers' WireGuard (`wg-firezone`, `wg-hub-ros` run in pods): 60 |

Garuda requires `infra_mesh.mtu >= 1400`, so `site_mtu >= 1280` (the IPv6
minimum; QUIC's 1228 fits).

**Why the tunnel servers' outer packet is not fragmented.** The WireGuard
interface MTU limits the **inner** packet; the encapsulated outer packet is
inner + 60 (IPv4 + UDP + WireGuard). `site_mtu = pod_mtu − 60` is exactly what
guarantees that this outer packet fits the pod MTU whole: a full-size client
packet leaves the tunnel server's pod at `site_mtu + 60 = pod_mtu`, rides the
mesh as `pod_mtu + 58 <= mesh` (Geneve; 60 is reserved for it) and the
underlay as `mesh + 60 = U` (WireGuard). WG overhead is applied **once per
layer**, to the outer packet — it is not subtracted a second time from the
inner payload, and no layer fragments.

Corrected inner QUIC UDP payload (= WG MTU − 28 for IPv4 IP+UDP), at
`site_mtu = 1280` (a site with a GCP edge, the local stand's numbers):

| Path / WG MTU | Inner UDP payload | ≥ 1200 floor? |
|---|---|---|
| `wg-firezone` 1280 | 1280 − 28 = **1252** | ✓ |
| `wg-hub-ros` (`site_mtu`, 1280) | 1280 − 28 = **1252** | ✓ |

All paths clear the RFC 9000 1200-byte floor. QUIC **works**;
it is UDP and is never MSS-clamped. The TCP MSS is a TCP value and is NOT
used as QUIC evidence — the QUIC levers are a consistent MTU + transiting ICMP
PTB (§3.4), both of which hold. A `wg-firezone` MTU increase is **not** needed
for QUIC.

---

## 7. Post-apply verification

After an apply, run `tofu plan -detailed-exitcode`; exit code 0 confirms there
is no drift. The only e2e suite is the local stand:
[`examples/local-stand/e2e/README.md`](../../examples/local-stand/e2e/README.md).
