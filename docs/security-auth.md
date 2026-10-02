# Security & Authentication

**Last verified against code on 2026-08-30**
<!-- Sources checked: hosts/shannon/docker-compose.yml, provisioning/ansible/templates/sssd.conf.j2 -->

Local lab subdomains run behind trusted TLS encryption entirely within the private network perimeter. This keeps dashboards secure and prevents data exposure to the public wide area internet connection.

## Reverse Proxy Architecture

* **The Entrance Engine:** Nginx Proxy Manager runs inside the Colima runtime on shannon.local, listening on ports 80 and 443\. All internal system domains map to this single junction point.
* **Dashboard Abstraction:** Rather than accessing applications via awkward socket definitions (e.g., 192.168.0.15:8200 for Vault or 192.168.0.15:9000 for Portainer), Nginx absorbs the traffic at the TLS boundary and passes it securely to internal container bridges.

## Automated Certificate Management

* **DNS Wildcard Loopback:** A wildcard host record is set inside the UCG-Max network configuration application. This maps any lookup matching \*.robotics-lab.org straight back to shannon.local's static IP address (192.168.0.15).
* **ACME DNS-01 Challenge Configuration:** Nginx Proxy Manager functions as a secure automated Let's Encrypt client. Rather than using an HTTP-01 challenge (which requires opening inbound router port 80 to the public web), it uses the **DNS-01 challenge**.
* **The Challenge Execution:** Nginx interacts with your public domain registrar's API (e.g., Cloudflare, Route53) to write a temporary text verification string. Let's Encrypt verifies this string globally and generates a matching wildcard certificate (\*.robotics-lab.org). This provides trusted HTTPS lane enforcement for all lab assets natively, without exposing internal addresses to public networks.

## Centralized User Authentication & Identity Management

To prevent file permission errors or account synchronization bugs across matching network file systems, a single user directory layer synchronizes all machine credentials.

### Authentik & LDAP Outpost Integration

* **Identity Master Plane (Authentik):** Deployed inside the core container stack on shannon.local, Authentik serves as the central directory database for passwords, groups, and permissions. It supports linking your primary upstream account profiles (such as Google OIDC or GitHub Developer IDs) to handle your root authorization panel.
  * Host-mapped HTTP port: `${AUTHENTIK_PORT_HTTP:-9002}` (container internal:9000) — see [`hosts/shannon/docker-compose.yml`](../hosts/shannon/docker-compose.yml) lines 132–133.
* **Directory Server Engine (LDAP Outpost):** Authentik projects its directory database to an internal LDAP provider. This provider listens locally across the control network on standard ports (389 for standard directory checks, 636 for secure encrypted handshakes).
* **The Master User Profile (labadmin):** A uniform user profile is created with numeric attributes synchronized across all layers:
  * **Unified Identifiers:** The same `labadmin` username exists on every node, but numeric UIDs are per-host by design (see [`provisioning/ansible/inventory.ini`](../provisioning/ansible/inventory.ini)): Shannon = 504, Fermi = 1000, Spark & Oppy = 1001. NFS exports from Fermi use `all_squash → anonuid/anongid=1000`, so cross-node file ownership stays consistent regardless of the client's local UID.
  * **Attributes Passing:** Custom metadata arrays inside Authentik pass home execution shells, default login tracking target directories, and system public SSH keys directly down to connected machines.

### Multi-Node Authentication Mapping

* **Asustor NAS Client Integration:** Linked to the active directory via ADM **Access Control \> Domain/LDAP** on fermi.local. Shared folder access control lists inherit this user tree directly, assigning explicit storage read/write boundaries to user identities.
* **Linux Client Interception (spark-902f.local):** Bound to the central LDAP endpoint using the System Security Services Daemon (SSSD) and Pluggable Authentication Modules (PAM). The local kernel passes initial shell authentication requests to shannon.local to match users and handle permissions. SSSD configuration is managed via [`provisioning/ansible/templates/sssd.conf.j2`](../provisioning/ansible/templates/sssd.conf.j2). Fermi consumes identity through its ADM domain binding above instead of SSSD.
* **Ubuntu Inference Workstation (oppy.local):** Re-imaged from Windows (2026-10-01) — now has full Linux break-glass parity with the other nodes: local `labadmin` (UID 1001) plus the maintenance SSH key, public-key-only sshd (see BREAKGLASS.md model). It sits in the `[compute]` Ansible inventory group, so the same SSSD/Authentik LDAP integration + break-glass key injection as spark applies via the common/compute roles; [`hosts/oppy/setup.sh`](../hosts/oppy/setup.sh) handles the non-privileged bring-up (vLLM on the RTX 5090 + Netdata + Portainer Edge).