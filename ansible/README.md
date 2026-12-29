# Kubeadm Day-0 & Secrets Ansible Project

## Setup

```bash
cd ansible
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
ansible-galaxy collection install -r requirements.yml
```
To Run:

```bash
ansible-playbook playbooks/main.yml
```

## Common Commands

```bash
# Sync only Ansible Vault secrets into the cluster (e.g. argocd-github-oauth)
ansible-playbook playbooks/site.yml --tags secrets

# Run only Day-0 bootstrap (Cilium + Argo CD + bootstrap/base)
ansible-playbook playbooks/site.yml --tags day0

# Full Day-0 + Secrets run
ansible-playbook playbooks/site.yml

# Syntax check
ansible-playbook --syntax-check playbooks/site.yml
```
