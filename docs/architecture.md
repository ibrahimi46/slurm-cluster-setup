# Architecture

- Head node: slurmctld, munge, NFS server, optional web dashboard.
- Compute nodes: slurmd, munge, NFS client.
- Shared dir: `/shared` exported from head node.
- Network: all nodes on same subnet, hostnames resolved via `/etc/hosts`.

Diagram (insert image `screenshots/arch.png`).
