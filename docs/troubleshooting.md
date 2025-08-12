# Troubleshooting

- Node shows `down` in sinfo:
  - On compute node: `systemctl status slurmd` and `systemctl status munge`
  - Check `/etc/slurm-llnl/slurm.conf` is identical on all nodes
  - Ensure `/etc/hosts` entries are consistent

- slurmctld won't start:
  - Check `journalctl -xeu slurmctld`
  - Check MailProg or ControlMachine in slurm.conf
