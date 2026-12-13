.PHONY: help setup all template infra tf-upgrade deps cluster ping kubeconfig destroy lint

ANSIBLE_DIR := ansible
TF_DIR      := terraform
PACKER_DIR  := packer

help: ## Show targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' $(MAKEFILE_LIST) | awk 'BEGIN {FS = ":.*?## "}; {printf "  %-12s %s\n", $$1, $$2}'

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

lint: ## Validate everything offline-ish
	cd $(PACKER_DIR) && packer validate -syntax-only .
	cd $(TF_DIR) && terraform fmt -check -recursive && terraform validate
	cd $(ANSIBLE_DIR) && ansible-playbook site.yml --syntax-check

destroy: ## Destroy all VMs (keeps the template)
	cd $(TF_DIR) && terraform destroy
