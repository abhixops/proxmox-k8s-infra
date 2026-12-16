.PHONY: help setup all template infra tf-upgrade deps cluster ping kubeconfig destroy \
	lint lint-tools lint-shell lint-terraform lint-packer lint-ansible

ANSIBLE_DIR := ansible
TF_DIR      := terraform
PACKER_DIR  := packer
SHELL_FILES := setup.sh packer/scripts/cleanup.sh

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-15s %s\n", $$1, $$2}'

setup: ## Interactive wizard: Proxmox access, VM counts, network -> config files
	./setup.sh

all: template infra cluster ## Full pipeline: Packer -> Terraform -> Ansible

template: ## Build the Ubuntu 24.04 template with Packer
	cd $(PACKER_DIR) && packer init . && packer validate . && packer build .

infra: ## Clone and provision the VMs with Terraform
	cd $(TF_DIR) && terraform init && terraform apply

tf-upgrade: ## Upgrade Terraform providers within versions.tf constraints (updates the lock file)
	cd $(TF_DIR) && terraform init -upgrade

deps: ## Install Ansible collections
	cd $(ANSIBLE_DIR) && ansible-galaxy collection install -r requirements.yml

cluster: deps ## Configure, harden and bootstrap Kubernetes with Ansible
	cd $(ANSIBLE_DIR) && ansible-playbook site.yml

ping: ## Check Ansible can reach every VM
	cd $(ANSIBLE_DIR) && ansible all -m ping

kubeconfig: ## Print how to use the fetched kubeconfig
	@echo 'export KUBECONFIG=$(CURDIR)/kubeconfig && kubectl get nodes -o wide'

lint: lint-shell lint-terraform lint-packer lint-ansible ## Run every check CI runs (needs no Proxmox access)

lint-tools: ## Install the pinned shell and Ansible linters (use a virtualenv)
	python3 -m pip install -r .github/lint-requirements.txt

lint-shell: ## ShellCheck + shfmt
	shellcheck --severity=warning $(SHELL_FILES)
	shfmt -i 2 -ci -d $(SHELL_FILES)

lint-terraform: ## terraform fmt + validate
	cd $(TF_DIR) && terraform fmt -check -diff -recursive
	cd $(TF_DIR) && terraform init -backend=false -input=false -lockfile=readonly && terraform validate

lint-packer: ## packer fmt + validate (uses the example credentials)
	cd $(PACKER_DIR) && packer fmt -check -diff .
	@# Packer only accepts var files ending in .hcl, so validate a git-ignored copy
	mkdir -p $(PACKER_DIR)/packer_cache
	cp $(PACKER_DIR)/credentials.auto.pkrvars.hcl.example $(PACKER_DIR)/packer_cache/example.pkrvars.hcl
	cd $(PACKER_DIR) && packer init . && packer validate -var-file=packer_cache/example.pkrvars.hcl .

lint-ansible: deps ## ansible-lint + playbook syntax check
	cd $(ANSIBLE_DIR) && ansible-lint --offline
	cd $(ANSIBLE_DIR) && ansible-playbook -i localhost, site.yml --syntax-check

destroy: ## Destroy all VMs (keeps the template)
	cd $(TF_DIR) && terraform destroy
