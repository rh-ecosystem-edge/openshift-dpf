# Include environment variables (skip for targets that don't need a .env)
ifeq ($(filter generate-env validate-env-files generate-env-test validate-env-test-files test-go-e2e test-manifest help delete-zt-tenant-cluster,$(MAKECMDGOALS)),)
include .env
export
endif

# GNU Make's include .env keeps surrounding quotes. Strip so
# KATA_ENABLED="true" still enables the kata path on make all.
KATA_ENABLED := $(patsubst "%",%,$(KATA_ENABLED))
KATA_ENABLED := $(patsubst '%',%,$(KATA_ENABLED))
export KATA_ENABLED

# Same for DPF_INSTALLER_ENABLED, which gates the make all/all-zt step lists.
DPF_INSTALLER_ENABLED := $(patsubst "%",%,$(DPF_INSTALLER_ENABLED))
DPF_INSTALLER_ENABLED := $(patsubst '%',%,$(DPF_INSTALLER_ENABLED))
export DPF_INSTALLER_ENABLED

# Script paths
CLUSTER_SCRIPT := scripts/cluster.sh
MANIFESTS_SCRIPT := scripts/manifests.sh
TOOLS_SCRIPT := scripts/tools.sh
DPF_SCRIPT := scripts/dpf.sh
VM_SCRIPT := scripts/vm.sh
UTILS_SCRIPT := scripts/utils.sh
POST_INSTALL_SCRIPT := scripts/post-install.sh
CUSTOM_POSTINSTALL_RUNNER := scripts/custom-postinstall-script.sh
VERIFY_SCRIPT := scripts/verify.sh
ENV_SCRIPT := scripts/env.sh
ENV_VALIDATION_SCRIPT := scripts/validate-env.sh

# Sanity tests script:
SANITY_CHECKS_SCRIPT := scripts/dpf-sanity-checks.sh

# Traffic flow tests script
TFT_SCRIPT := scripts/traffic-flow-tests.sh

# Stress testing script
STRESS_SCRIPT := scripts/stress.sh

# Worker provisioning script
WORKER_SCRIPT := scripts/worker.sh

# External dpf-installer integration
DPF_INSTALLER_SCRIPT := scripts/dpf-installer.sh

# Worker Secure Boot helper
WORKER_SECURE_BOOT_SCRIPT := scripts/worker-secure-boot.sh

# Full teardown orchestration (VMs, workers, Assisted Installer)
CLEANUP_SCRIPT := scripts/cleanup.sh

# Zero Trust tenant HostedCluster (physical workers + MCE Agent)
ZT_TENANT_SCRIPT := scripts/zt-tenant-cluster.sh

.PHONY: all
all: validate-environment
	@mkdir -p logs
	@bash -o pipefail -c '$(MAKE) _all 2>&1 | tee "logs/make_all_$(shell date +%Y%m%d_%H%M%S).log"'

# DPF_INSTALLER_ENABLED=true replaces this repo's own DPF deployment steps
# (and host worker provisioning) with the external dpf-installer: it deploys
# the operator, DPU services, and hosted cluster, and provisions the workers
# itself once the management cluster exists. The _restore-host-trusted-dpus
# step is also covered: dpf-installer restores host RShim and host privilege
# on every known DPU BMC (prepare_dpu_for_host_trusted) at the start of its
# workers phase.
ifeq ($(DPF_INSTALLER_ENABLED),true)
ALL_STEPS := validate-host-trusted-mode verify-files check-cluster create-vms prepare-manifests cluster-install update-etc-hosts kubeconfig _deploy-dpf-installer
else
ALL_STEPS := validate-host-trusted-mode verify-files _restore-host-trusted-dpus check-cluster create-vms prepare-manifests cluster-install update-etc-hosts kubeconfig add-worker-nodes deploy-dpf prepare-dpu-files deploy-dpu-services enable-ovn-injector deploy-observability
endif
ifeq ($(KATA_ENABLED),true)
ifneq ($(DPF_INSTALLER_ENABLED),true)
ALL_STEPS += enable-kata
endif
endif
# User-supplied post-install script runs last so it can build on the full deployment.
ALL_STEPS += run-custom-postinstall-script

.PHONY: _all
_all: $(ALL_STEPS)
	@echo ""
	@echo "================================================================================"
	@echo "✅ DPF Installation Complete!"
	@echo "================================================================================"
ifeq ($(DPF_INSTALLER_ENABLED),true)
	@$(DPF_INSTALLER_SCRIPT) verify
else
	@$(VERIFY_SCRIPT) verify-deployment
endif

.PHONY: create-base-cluster
create-base-cluster: validate-environment verify-files check-cluster create-vms prepare-manifests cluster-install update-etc-hosts kubeconfig _poweron-workers add-worker-nodes verify-workers
.NOTPARALLEL: create-base-cluster

.PHONY: all-zt
all-zt: DPF_DEPLOYMENT_MODE = zero-trust
all-zt: validate-environment
	@mkdir -p logs
	@bash -o pipefail -c '$(MAKE) _all-zt DPF_DEPLOYMENT_MODE=zero-trust 2>&1 | tee "logs/make_all_zt_$(shell date +%Y%m%d_%H%M%S).log"'

# Zero Trust installation through DPU services and authorization.
# Host worker/BMO provisioning, OVN injection, Kata, and trusted verification
# are deliberately excluded. With VERIFY_DEPLOYMENT=true it ends by waiting for
# every listed DPU to be Ready and the hosted cluster operators to be stable.
# The tenant phase is opt-in via ZT_DEPLOY_TENANT_CLUSTER=true: the first step
# then validates the tenant env surface so a bad ZT_TENANT_* value fails before
# the cluster work, and the last line deploys the tenant. Both are no-ops unless
# the flag is true; the decision lives in scripts/zt-tenant-cluster.sh.
# DPF_INSTALLER_ENABLED=true hands the DPF deployment to the external
# dpf-installer instead; it powers the chassis on itself, resets the DPU BMC
# host privilege controls, and provisions every DPU over Redfish.
ifeq ($(DPF_INSTALLER_ENABLED),true)
ZT_ALL_STEPS := validate-zt-tenant-config validate-zt-mode verify-files check-cluster create-vms prepare-manifests cluster-install update-etc-hosts kubeconfig _poweron-workers _deploy-dpf-installer
else
ZT_ALL_STEPS := validate-zt-tenant-config validate-zt-mode verify-files check-cluster create-vms prepare-manifests cluster-install update-etc-hosts kubeconfig _poweron-workers reset-dpu-privilege-controls deploy-dpf prepare-dpu-files deploy-dpu-services deploy-observability
endif

# User-supplied post-install script runs last so it can build on the full
# deployment (both paths).
ZT_ALL_STEPS += run-custom-postinstall-script

.NOTPARALLEL: _all-zt
.PHONY: _all-zt
_all-zt: $(ZT_ALL_STEPS)
	@echo ""
	@echo "================================================================================"
	@echo "Zero Trust DPF, hosted-cluster, and DPU service configuration complete"
	@echo "================================================================================"
ifeq ($(DPF_INSTALLER_ENABLED),true)
	@$(DPF_INSTALLER_SCRIPT) verify
else
	@$(VERIFY_SCRIPT) verify-zt-deployment
endif
	@bash $(ZT_TENANT_SCRIPT) deploy-if-enabled

.PHONY: validate-zt-mode
validate-zt-mode:
	@$(ENV_VALIDATION_SCRIPT) validate-zt-mode

.PHONY: validate-host-trusted-mode
validate-host-trusted-mode:
	@$(ENV_VALIDATION_SCRIPT) validate-host-trusted-mode

.PHONY: validate-environment
validate-environment:
	@$(ENV_VALIDATION_SCRIPT) preflight

# Full workflows validate before their steps. Keep their internal power-on
# invocation free of a second validation pass; the standalone target validates
# through scripts/validate-env.sh.
.PHONY: _poweron-workers
_poweron-workers:
	@$(WORKER_SCRIPT) poweron-workers

.PHONY: _restore-host-trusted-dpus
_restore-host-trusted-dpus:
	@$(WORKER_SCRIPT) restore-host-trusted-dpus

# Workflow-internal dpf-installer step; validation runs once at the workflow
# entry (make all / make all-zt). The standalone deploy-dpf-installer target
# validates through scripts/validate-env.sh first.
.PHONY: _deploy-dpf-installer
_deploy-dpf-installer:
	@$(DPF_INSTALLER_SCRIPT) install

.PHONY: verify-files
verify-files:
	@$(UTILS_SCRIPT) verify-files

.PHONY: clean
clean:
	@$(CLUSTER_SCRIPT) clean

.PHONY: aicli-list
aicli-list:
	@bash -c 'source scripts/env.sh && aicli list clusters'
	
.PHONY: delete-cluster
delete-cluster:
	@$(CLUSTER_SCRIPT) delete-cluster

.PHONY: check-cluster
check-cluster:
	@$(CLUSTER_SCRIPT) check-create-cluster

.PHONY: create-cluster
create-cluster:
	@$(CLUSTER_SCRIPT) check-create-cluster

.PHONY: create-day2-cluster
create-day2-cluster:
	@$(CLUSTER_SCRIPT) create-day2-cluster

.PHONY: get-day2-iso
get-day2-iso: create-day2-cluster
	@$(CLUSTER_SCRIPT) get-day2-iso

.PHONY: prepare-manifests
prepare-manifests:
	@$(MANIFESTS_SCRIPT) prepare-manifests

.PHONY: update-paths
update-paths:
	@$(MANIFESTS_SCRIPT) prepare-manifests

.PHONY: download-iso
download-iso:
	@$(CLUSTER_SCRIPT) download-iso

.PHONY: create-vms
create-vms: download-iso
	@$(VM_SCRIPT) create

.PHONY: delete-vms
delete-vms:
	@$(VM_SCRIPT) delete


.PHONY: download-day2-iso
download-day2-iso: create-day2-cluster
	@$(CLUSTER_SCRIPT) download-day2-iso

.PHONY: create-worker-vms
create-worker-vms: download-day2-iso
	@$(VM_SCRIPT) create-worker-vms

.PHONY: delete-worker-vms
delete-worker-vms:
	@$(VM_SCRIPT) delete-worker-vms

.PHONY: add-vm-workers
add-vm-workers:
	@set -e; \
	if [ "$(VM_WORKER_COUNT)" = "0" ] || [ -z "$(VM_WORKER_COUNT)" ]; then \
		echo "VM_WORKER_COUNT=0, skipping VM worker provisioning"; \
	else \
		$(MAKE) create-worker-vms; \
		echo "================================================================================"; \
		echo "Adding VM worker nodes via Assisted Installer day2 flow..."; \
		echo "================================================================================"; \
		$(CLUSTER_SCRIPT) install-day2-hosts; \
		if [ "$(AUTO_APPROVE_WORKER_CSR)" = "true" ]; then \
			echo ""; \
			echo "AUTO_APPROVE_WORKER_CSR=true - Deploying CSR auto-approver CronJob..."; \
			$(WORKER_SCRIPT) deploy-csr-auto-approver; \
		else \
			echo ""; \
			$(WORKER_SCRIPT) display-manual-csr-instructions; \
		fi; \
		echo ""; \
		echo "================================================================================"; \
		echo "VM worker node provisioning complete!"; \
		echo "Run 'make worker-status' to verify nodes joined the cluster."; \
		echo "================================================================================"; \
	fi

.PHONY: install-day2-hosts
install-day2-hosts:
	@$(CLUSTER_SCRIPT) install-day2-hosts

.PHONY: cluster-start
cluster-start:
	@$(CLUSTER_SCRIPT) start-cluster-installation

.PHONY: cluster-install
cluster-install:
	@$(CLUSTER_SCRIPT) cluster-install

.PHONY: wait-for-status
wait-for-status:
	@$(CLUSTER_SCRIPT) wait-for-status "$(STATUS)"

.PHONY: wait-for-ready
wait-for-ready:
	@$(MAKE) wait-for-status STATUS=ready

.PHONY: wait-for-installed
wait-for-installed:
	@$(MAKE) wait-for-status STATUS=installed

.PHONY: enable-storage
enable-storage:
	@$(MANIFESTS_SCRIPT) enable-storage

.PHONY: prepare-dpf-manifests
prepare-dpf-manifests:
	@$(MANIFESTS_SCRIPT) prepare-dpf-manifests

.PHONY: upgrade-management
upgrade-management:
	@scripts/upgrade-management.sh

.PHONY: upgrade-hosted
upgrade-hosted:
	@scripts/upgrade-hosted.sh

.PHONY: upgrade-dpu
upgrade-dpu:
	@scripts/upgrade-dpu.sh

.PHONY: upgrade-dpf
upgrade-dpf: install-helm
	@scripts/dpf-upgrade.sh interactive

.PHONY: deploy-dpf-installer
deploy-dpf-installer: validate-dpf-installer
	@$(DPF_INSTALLER_SCRIPT) install

.PHONY: generate-dpf-installer-env
generate-dpf-installer-env: validate-dpf-installer
	@$(DPF_INSTALLER_SCRIPT) generate-env

.PHONY: validate-dpf-installer
validate-dpf-installer:
	@$(ENV_VALIDATION_SCRIPT) validate-dpf-installer

.PHONY: deploy-argocd
deploy-argocd: install-helm
	@$(DPF_SCRIPT) deploy-argocd

.PHONY: deploy-maintenance-operator
deploy-maintenance-operator: install-helm
	@$(DPF_SCRIPT) deploy-maintenance-operator

.PHONY: deploy-dpf
deploy-dpf: prepare-dpf-manifests
	@$(DPF_SCRIPT) apply-dpf

.PHONY: prepare-dpu-files
prepare-dpu-files:
	@$(POST_INSTALL_SCRIPT) prepare

.PHONY: generate-overrides
generate-overrides:
	@$(POST_INSTALL_SCRIPT) generate-overrides

.PHONY: deploy-dpu-services
deploy-dpu-services: prepare-dpu-files
	@$(POST_INSTALL_SCRIPT) apply

.PHONY: prepare-zt-dpu-services
prepare-zt-dpu-services: validate-zt-mode
	@$(POST_INSTALL_SCRIPT) prepare-zt-services

.PHONY: scale-out-zt-dpus
scale-out-zt-dpus: validate-zt-mode prepare-dpf-manifests
	@$(WORKER_SCRIPT) poweron-workers
	@$(WORKER_SCRIPT) reset-dpu-privilege-controls
	@$(DPF_SCRIPT) scale-out-zero-trust-dpus
	@$(POST_INSTALL_SCRIPT) prepare-zt-services
	@$(POST_INSTALL_SCRIPT) update-zt-hbn-config
	@$(POST_INSTALL_SCRIPT) print-zt-provisioning-instructions
	@$(VERIFY_SCRIPT) verify-zt-deployment

.PHONY: scale-in-zt-dpus
scale-in-zt-dpus: validate-zt-mode
	@$(DPF_SCRIPT) scale-in-zero-trust-dpus "$(DPU_NODE)"
	@$(POST_INSTALL_SCRIPT) prepare-zt-services
	@$(POST_INSTALL_SCRIPT) update-zt-hbn-config

# Three-cluster Zero Trust CI: MCE + Agent NodePool tenant on same physical hosts as DPU workers.
# Prerequisites: DPU HostedCluster + DPFHCPProvisioner Ready (e.g. make all-zt); set ZT_TENANT_* (see docs).
# Runs at the end of `make all-zt` when ZT_DEPLOY_TENANT_CLUSTER=true.
.PHONY: deploy-zt-tenant-cluster
deploy-zt-tenant-cluster:
	@bash $(ZT_TENANT_SCRIPT) deploy

# Offline tenant env check; first step of all-zt (no-op unless
# ZT_DEPLOY_TENANT_CLUSTER=true, decided in scripts/zt-tenant-cluster.sh).
.PHONY: validate-zt-tenant-config
validate-zt-tenant-config:
	@bash $(ZT_TENANT_SCRIPT) preflight

.PHONY: deploy-observability
deploy-observability:
	@$(POST_INSTALL_SCRIPT) observability

.PHONY: run-custom-postinstall-script
run-custom-postinstall-script:
	@$(CUSTOM_POSTINSTALL_RUNNER) run

.PHONY: deploy-hypershift
deploy-hypershift: install-helm
	@$(DPF_SCRIPT) deploy-hypershift

.PHONY: deploy-dpfhcp
deploy-dpfhcp: install-helm
	@$(DPF_SCRIPT) deploy-dpfhcp

.PHONY: deploy-hosted-cluster
deploy-hosted-cluster: install-helm
	@$(DPF_SCRIPT) deploy-hosted-cluster

.PHONY: create-ignition-template
create-ignition-template:
	@$(DPF_SCRIPT) create-ignition-template

.PHONY: redeploy-dpu
redeploy-dpu:
	@$(POST_INSTALL_SCRIPT) redeploy

.PHONY: configure-flannel
configure-flannel: deploy-dpu-services
	@echo "✅ Flannel IPAM controller is deployed as part of DPU services"

.PHONY: enable-ovn-injector
enable-ovn-injector:
	@scripts/enable-ovn-injector.sh

.PHONY: enable-kata
enable-kata:
	@scripts/enable-kata.sh enable

.PHONY: enable-argus
enable-argus:
	@scripts/enable-argus.sh enable

.PHONY: deploy-kata-test
deploy-kata-test:
	@scripts/enable-kata.sh deploy-test

.PHONY: cleanup-kata-vfs
cleanup-kata-vfs:
	@scripts/enable-kata.sh cleanup-vfs

.PHONY: deploy-core-operator-sources
deploy-core-operator-sources:
	@$(MANIFESTS_SCRIPT) deploy-core-operator-sources

.PHONY: update-etc-hosts
update-etc-hosts:
	@scripts/update-etc-hosts.sh update_etc_hosts

.PHONY: delete-zt-tenant-cluster
delete-zt-tenant-cluster:
	@bash $(CLEANUP_SCRIPT) delete-zt-tenant-cluster

.PHONY: clean-all
clean-all:
	@$(DPF_INSTALLER_SCRIPT) clean
	@bash $(CLEANUP_SCRIPT) clean-all

.PHONY: reset-to-base-cluster
reset-to-base-cluster:
	@$(MAKE) undeploy-observability
	@$(MAKE) undeploy-ovn-injector
	@$(MAKE) undeploy-dpu-services
	@$(MAKE) delete-all-workers
	@$(MAKE) undeploy-hosted-cluster
	@$(MAKE) undeploy-hypershift
	@$(MAKE) undeploy-metallb
	@$(MAKE) undeploy-dpf
	@$(MAKE) undeploy-cert-manager
	@$(MAKE) undeploy-nfd
	@$(MAKE) undeploy-maintenance-operator
	@$(MAKE) undeploy-argocd
	@echo ""
	@echo "================================================================================"
	@echo "Cluster reset to compact cluster state complete."
	@echo "================================================================================"

.PHONY: delete-all-workers
delete-all-workers:
	@$(WORKER_SCRIPT) delete-all-workers

.PHONY: undeploy-observability
undeploy-observability:
	@$(POST_INSTALL_SCRIPT) undeploy-observability

.PHONY: undeploy-ovn-injector
undeploy-ovn-injector:
	@scripts/enable-ovn-injector.sh disable

.PHONY: undeploy-dpu-services
undeploy-dpu-services:
	@$(POST_INSTALL_SCRIPT) undeploy-dpu-services

.PHONY: undeploy-hosted-cluster
undeploy-hosted-cluster:
	@$(DPF_SCRIPT) undeploy-hosted-cluster

.PHONY: undeploy-hypershift
undeploy-hypershift:
	@$(DPF_SCRIPT) undeploy-hypershift

.PHONY: undeploy-dpf
undeploy-dpf:
	@$(DPF_SCRIPT) undeploy-dpf

.PHONY: undeploy-metallb
undeploy-metallb:
	@$(DPF_SCRIPT) undeploy-metallb

.PHONY: undeploy-nfd
undeploy-nfd:
	@$(DPF_SCRIPT) undeploy-nfd

.PHONY: undeploy-argocd
undeploy-argocd:
	@$(DPF_SCRIPT) undeploy-argocd

.PHONY: undeploy-maintenance-operator
undeploy-maintenance-operator:
	@$(DPF_SCRIPT) undeploy-maintenance-operator

.PHONY: undeploy-cert-manager
undeploy-cert-manager:
	@$(DPF_SCRIPT) undeploy-cert-manager

.PHONY: kubeconfig
kubeconfig:
	@$(CLUSTER_SCRIPT) get-kubeconfig

.PHONY: kubeadmin-password
kubeadmin-password:
	@$(CLUSTER_SCRIPT) get-kubeadmin-password

.PHONY: poweron-workers
poweron-workers: validate-worker-power-on
	@$(WORKER_SCRIPT) poweron-workers

.PHONY: restore-host-trusted-dpus
restore-host-trusted-dpus: validate-worker-power-on
	@$(WORKER_SCRIPT) restore-host-trusted-dpus

.PHONY: reset-dpu-privilege-controls
reset-dpu-privilege-controls:
	@$(WORKER_SCRIPT) reset-dpu-privilege-controls

.PHONY: validate-worker-power-on
validate-worker-power-on:
	@$(ENV_VALIDATION_SCRIPT) validate-worker-power-on

.PHONY: deploy-nfd
deploy-nfd:
	@$(DPF_SCRIPT) deploy-nfd

.PHONY: deploy-metallb
deploy-metallb:
	@$(DPF_SCRIPT) deploy-metallb

.PHONY: deploy-lso
deploy-lso:
	@$(CLUSTER_SCRIPT) deploy-lso

.PHONY: deploy-odf
deploy-odf:
	@$(CLUSTER_SCRIPT) deploy-odf

.PHONY: deploy-lvms
deploy-lvms:
	@$(CLUSTER_SCRIPT) deploy-lvm

.PHONY: install-hypershift
install-hypershift:
	@$(TOOLS_SCRIPT) install-hypershift

.PHONY: deploy-mce
deploy-mce:
	@$(TOOLS_SCRIPT) deploy-mce

.PHONY: install-hypershift-mce
install-hypershift-mce: deploy-mce

.PHONY: install-helm
install-helm:
	@$(TOOLS_SCRIPT) install-helm

.PHONY: run-dpf-sanity
run-dpf-sanity:
	@echo "Running $(SANITY_CHECKS_SCRIPT) ..."
	@$(SANITY_CHECKS_SCRIPT)

# E2E Tests (library-import based, runs against pre-existing deployment)
E2E_GO_LABEL_FILTER ?= dpudeployment-lifecycle
# Allow long-running cluster provisioning and recovery checks to complete.
E2E_GINKGO_TIMEOUT ?= 4h
# Leave time for AfterSuite diagnostics and cleanup after Ginkgo's deadline.
E2E_GINKGO_GRACE_PERIOD ?= 10m
# Leave time for Ginkgo to report failures and run cleanup after its deadline.
E2E_GO_TIMEOUT ?= 4h30m
E2E_ENV_FILE ?= .env.test
E2E_ENV_FILE := $(abspath $(E2E_ENV_FILE))

test-go-e2e:
	@echo "================================================================================"
	@echo "Running Go E2E tests (label-filter: $(E2E_GO_LABEL_FILTER))..."
	@echo "  ENV_FILE: $(E2E_ENV_FILE)"
	@echo "================================================================================"
	cd test && GOTOOLCHAIN=auto go test -v -count=1 -timeout $(E2E_GO_TIMEOUT) ./e2e/ \
		-ginkgo.v \
		-ginkgo.timeout=$(E2E_GINKGO_TIMEOUT) \
		-ginkgo.grace-period=$(E2E_GINKGO_GRACE_PERIOD) \
		-ginkgo.label-filter="$(E2E_GO_LABEL_FILTER)" \
		-env-file="$(E2E_ENV_FILE)"

.PHONY: test-manifest
test-manifest:
	cd test && GOTOOLCHAIN=auto go test ./manifest -v

# Traffic Flow Tests
.PHONY: run-traffic-flow-tests
run-traffic-flow-tests:
	@echo "================================================================================"
	@echo "Running Traffic Flow Tests..."
	@echo "================================================================================"
	@$(TFT_SCRIPT) run-full

.PHONY: tft-setup
tft-setup:
	@echo "Setting up Traffic Flow Tests environment..."
	@$(TFT_SCRIPT) setup

.PHONY: tft-cleanup
tft-cleanup:
	@echo "Cleaning up Traffic Flow Tests..."
	@$(TFT_SCRIPT) cleanup

.PHONY: tft-show-config
tft-show-config:
	@$(TFT_SCRIPT) show-config

.PHONY: tft-results
tft-results:
	@$(TFT_SCRIPT) show-results

# Stress Testing
.PHONY: stress-setup
stress-setup:
	@$(STRESS_SCRIPT) setup

.PHONY: stress
stress: stress-setup
	@$(STRESS_SCRIPT) run

.PHONY: stress-verify
stress-verify:
	@$(STRESS_SCRIPT) verify

.PHONY: stress-cleanup
stress-cleanup:
	@$(STRESS_SCRIPT) cleanup

.PHONY: add-worker-nodes
add-worker-nodes:
	@echo "================================================================================"
	@echo "Adding worker nodes via BMO/Redfish provisioning..."
	@echo "================================================================================"
	@mkdir -p $(GENERATED_DIR)/worker-provisioning
	@$(WORKER_SCRIPT) provision-all-workers
	@if [ "$(AUTO_APPROVE_WORKER_CSR)" = "true" ]; then \
		echo ""; \
		echo "AUTO_APPROVE_WORKER_CSR=true - Deploying CSR auto-approver CronJob..."; \
		$(WORKER_SCRIPT) deploy-csr-auto-approver; \
	else \
		echo ""; \
		$(WORKER_SCRIPT) display-manual-csr-instructions; \
	fi
	@echo ""
	@echo "================================================================================"
	@echo "Worker node provisioning initiated!"
	@echo "Generated manifests: $(GENERATED_DIR)/worker-provisioning/"
	@echo "Run 'make worker-status' to monitor progress."
	@echo "================================================================================"

.PHONY: worker-status
worker-status:
	@$(WORKER_SCRIPT) display-worker-status

.PHONY: worker-secure-boot
worker-secure-boot:
	@case "$(SECURE_BOOT_ACTION)" in \
		show) $(WORKER_SECURE_BOOT_SCRIPT) show "$(WORKER_INDEX)" ;; \
		set) $(WORKER_SECURE_BOOT_SCRIPT) set "$(WORKER_INDEX)" "$(SECURE_BOOT_STATE)" ;; \
		wait) \
			if [ -n "$(SECURE_BOOT_TIMEOUT_MINUTES)" ]; then \
				$(WORKER_SECURE_BOOT_SCRIPT) wait "$(WORKER_INDEX)" "$(SECURE_BOOT_STATE)" "$(SECURE_BOOT_TIMEOUT_MINUTES)"; \
			else \
				$(WORKER_SECURE_BOOT_SCRIPT) wait "$(WORKER_INDEX)" "$(SECURE_BOOT_STATE)"; \
			fi ;; \
		all) \
			if [ -n "$(SECURE_BOOT_TIMEOUT_MINUTES)" ]; then \
				$(WORKER_SECURE_BOOT_SCRIPT) all "$(SECURE_BOOT_STATE)" "$(SECURE_BOOT_TIMEOUT_MINUTES)"; \
			else \
				$(WORKER_SECURE_BOOT_SCRIPT) all "$(SECURE_BOOT_STATE)"; \
			fi ;; \
		*) \
			echo "Usage: make worker-secure-boot SECURE_BOOT_ACTION=show WORKER_INDEX=1"; \
			echo "   or: make worker-secure-boot SECURE_BOOT_ACTION=set WORKER_INDEX=1 SECURE_BOOT_STATE=enable"; \
			echo "   or: make worker-secure-boot SECURE_BOOT_ACTION=wait WORKER_INDEX=1 SECURE_BOOT_STATE=enable [SECURE_BOOT_TIMEOUT_MINUTES=15]"; \
			echo "   or: make worker-secure-boot SECURE_BOOT_ACTION=all SECURE_BOOT_STATE=enable [SECURE_BOOT_TIMEOUT_MINUTES=15]"; \
			exit 2 ;; \
	esac

.PHONY: worker-secure-boot-enable
worker-secure-boot-enable:
	@if [ -n "$(SECURE_BOOT_TIMEOUT_MINUTES)" ]; then \
		$(WORKER_SECURE_BOOT_SCRIPT) all enable "$(SECURE_BOOT_TIMEOUT_MINUTES)"; \
	else \
		$(WORKER_SECURE_BOOT_SCRIPT) all enable; \
	fi

.PHONY: worker-secure-boot-disable
worker-secure-boot-disable:
	@if [ -n "$(SECURE_BOOT_TIMEOUT_MINUTES)" ]; then \
		$(WORKER_SECURE_BOOT_SCRIPT) all disable "$(SECURE_BOOT_TIMEOUT_MINUTES)"; \
	else \
		$(WORKER_SECURE_BOOT_SCRIPT) all disable; \
	fi

.PHONY: delete-worker
delete-worker:
	@if [ -z "$(WORKER_NAME)" ]; then \
		echo "ERROR: WORKER_NAME not specified"; \
		echo "Usage: make delete-worker WORKER_NAME=<bmh-name|machine-name>"; \
		echo ""; \
		echo "Examples:"; \
		echo "  make delete-worker WORKER_NAME=nvd-srv-27       (BMH name)"; \
		echo "  make delete-worker WORKER_NAME=worker-dpu-k9dgj (Machine name)"; \
		exit 1; \
	fi
	@echo "================================================================================"
	@echo "Deleting worker: $(WORKER_NAME)"
	@echo "================================================================================"
	@$(WORKER_SCRIPT) delete-worker $(WORKER_NAME)
	@echo ""
	@echo "================================================================================"
	@echo "Worker deletion completed!"
	@echo "Run 'make worker-status' to verify."
	@echo "================================================================================"

.PHONY: approve-worker-csrs
approve-worker-csrs:
	@$(WORKER_SCRIPT) approve-worker-csrs

.PHONY: deploy-csr-approver
deploy-csr-approver:
	@echo "Deploying CSR auto-approver for host cluster workers..."
	@$(WORKER_SCRIPT) deploy-csr-auto-approver

.PHONY: delete-csr-approver
delete-csr-approver:
	@$(WORKER_SCRIPT) delete-csr-auto-approver

.PHONY: delete-dpf-hcp-provisioner-operator
delete-dpf-hcp-provisioner-operator:
	@echo "Deleting DPF HCP Provisioner Operator..."
	@$(DPF_SCRIPT) delete-dpf-hcp-provisioner-operator

# Proxy for remote cluster access
.PHONY: deploy-proxy
deploy-proxy:
	@scripts/proxy/deploy.sh

# Verification targets
.PHONY: dump-system-status
dump-system-status:
	@$(UTILS_SCRIPT) dump-system-status "$(or $(REASON),manual)"

.PHONY: verify-deployment
verify-deployment:
ifeq ($(DPF_INSTALLER_ENABLED),true)
	@VERIFY_DEPLOYMENT=true $(DPF_INSTALLER_SCRIPT) verify
else
	@VERIFY_DEPLOYMENT=true $(VERIFY_SCRIPT) verify-deployment
endif

.PHONY: verify-zt-deployment
verify-zt-deployment:
ifeq ($(DPF_INSTALLER_ENABLED),true)
	@VERIFY_DEPLOYMENT=true $(DPF_INSTALLER_SCRIPT) verify
else
	@VERIFY_DEPLOYMENT=true $(VERIFY_SCRIPT) verify-zt-deployment
endif

.PHONY: verify-zt-host-restriction
verify-zt-host-restriction:
	@$(VERIFY_SCRIPT) verify-zt-host-restriction

.PHONY: verify-workers
verify-workers:
	@$(VERIFY_SCRIPT) verify-workers

.PHONY: verify-dpu-nodes
verify-dpu-nodes:
	@$(VERIFY_SCRIPT) verify-dpu-nodes

.PHONY: verify-dpudeployment
verify-dpudeployment:
	@$(VERIFY_SCRIPT) verify-dpudeployment

.PHONY: validate-env-files
validate-env-files:
	@$(ENV_VALIDATION_SCRIPT) validate-env-files

FORCE ?= false
.PHONY: generate-env
generate-env: validate-env-files
	@$(ENV_SCRIPT) generate-env $(FORCE)

.PHONY: validate-env-test-files
validate-env-test-files:
	@$(ENV_VALIDATION_SCRIPT) validate-env-test-files

.PHONY: generate-env-test
generate-env-test: validate-env-test-files
	@$(ENV_SCRIPT) generate-env-test $(FORCE)

.PHONY: help
help:
	@echo "Available targets:"
	@echo "Environment Validation:"
	@echo "  validate-environment - Run configuration preflight checks once before a deployment workflow"
	@echo "  validate-env-files   - Check ci/env.defaults and ci/env.template consistency"
	@echo ""
	@echo "Cluster Management:"
	@echo "  all               - Complete setup: verify, create cluster, VMs, install, and wait for completion (enable-kata last if KATA_ENABLED=true)"
	@echo "  create-base-cluster - Create and install a base OpenShift cluster through worker provisioning"
	@echo "  all-zt            - Zero Trust setup through DPU services and hosted-cluster authorization"
	@echo "                     Set ZT_DEPLOY_TENANT_CLUSTER=true to end with the tenant HostedCluster (full flow)"
	@echo "  deploy-zt-tenant-cluster - After all-zt: tenant HostedCluster on physical hosts (MCE Agent + BMH; see docs)"
	@echo "  delete-zt-tenant-cluster - Deprovision one tenant by name with TENANT_NAME=tenant2"
	@echo "  create-cluster    - Create a new cluster"
	@echo "  create-day2-cluster - Create a day2 cluster for worker nodes with DPUs"
	@echo "  get-day2-iso      - Get ISO URL for worker nodes with DPUs (uses day2 cluster)"
	@echo "  download-iso      - Download the ISO for master nodes"
	@echo "  prepare-manifests - Prepare required manifests"
	@echo "  deploy-core-operator-sources - Deploy NFD & SR-IOV subscriptions and CatalogSource"
	@echo "  delete-cluster    - Delete the cluster"
	@echo "  clean            - Remove generated files"
	@echo "  clean-all        - Delete libvirt VMs, delete cluster and generated files, power off physical workers (ipmitool)"
	@echo "                     Set POWER_OFF_WORKERS=false to leave physical workers powered on"
	@echo "  reset-to-base-cluster      - Remove all DPF components, workers, and prereqs (full reset)"
	@echo "  undeploy-observability     - Remove observability stack (Grafana, metrics, dashboards)"
	@echo "  undeploy-ovn-injector      - Remove OVN resource injector"
	@echo "  undeploy-dpu-services      - Remove DPU services (DPUDeployment, BFB, configs)"
	@echo "  delete-all-workers         - Delete all non-control-plane worker nodes"
	@echo "  undeploy-hosted-cluster    - Remove hosted cluster and DPF HCP provisioner"
	@echo "  undeploy-hypershift        - Remove HyperShift operator"
	@echo "  undeploy-dpf               - Remove DPF operator and generated CRs"
	@echo "  undeploy-metallb           - Remove MetalLB operator"
	@echo "  undeploy-nfd               - Remove NFD operator"
	@echo "  undeploy-cert-manager      - Remove cert-manager"
	@echo "  undeploy-argocd            - Remove GitOps/ArgoCD operator"
	@echo "  undeploy-maintenance-operator - Remove Maintenance Operator"
	@echo ""
	@echo "VM Management:"
	@echo "  create-vms        - Create virtual machines for the cluster"
	@echo "  delete-vms        - Delete virtual machines"
	@echo "  add-vm-workers    - Add VM worker nodes via Assisted Installer day2 flow (full lifecycle)"
	@echo "  create-worker-vms - Create worker VMs from day2 ISO (idempotent, skips existing VMs)"
	@echo "  delete-worker-vms - Delete worker VMs"
	@echo "  download-day2-iso - Download day2 ISO for worker VMs (depends on create-day2-cluster)"
	@echo "  install-day2-hosts - Bind and start installation for discovered day2 hosts"
	@echo ""
	@echo "Installation and Status:"
	@echo "  cluster-install   - Start cluster installation (includes waiting for ready and installed status)"
	@echo "  cluster-start     - Start cluster installation without waiting"
	@echo "  wait-for-status   - Wait for specific cluster status (use STATUS=desired_status)"
	@echo "  wait-for-ready    - Wait for cluster ready status"
	@echo "  wait-for-installed - Wait for cluster installed status"
	@echo "  kubeconfig       - Download cluster kubeconfig if not exists"
	@echo "  kubeadmin-password - Download kubeadmin password for the cluster"
	@echo ""
	@echo "DPF Installation:"
	@echo "  deploy-argocd     - Deploy GitOps operator"
	@echo "  deploy-maintenance-operator - Deploy Maintenance Operator (standalone)"
	@echo "  deploy-dpf        - Deploy DPF operator (automatically deploys prerequisites for v25.7+)"
	@echo "  deploy-dpf-installer - Deploy DPF through the external dpf-installer (requires DPF_INSTALLER_ENABLED=true)"
	@echo "  generate-dpf-installer-env - Generate the dpf-installer .env from this repo's .env (requires DPF_INSTALLER_ENABLED=true)"
	@echo "  validate-dpf-installer - Validate the dpf-installer configuration"
	@echo "  prepare-dpf-manifests - Prepare DPF installation manifests"
	@echo "  update-etc-hosts - Update /etc/hosts with cluster entries"
	@echo "  deploy-nfd       - Deploy NFD operator directly from source"
	@echo "  deploy-metallb   - Deploy MetalLB operator for LoadBalancer support (only if HYPERSHIFT_API_IP is set; IPAddressPool/L2Advertisement managed by dpf-hcp-provisioner-operator)"
	@echo "  deploy-lso       - Deploy Local Storage Operator for block storage (multi-node only; skipped if SKIP_DEPLOY_STORAGE=true)"
	@echo "  deploy-lso       - Deploy Local Storage Operator for block storage (multi-node only; skipped if SKIP_DEPLOY_STORAGE=true)"
	@echo "  deploy-lvms      - Deploy LVMS (Logical Volume Manager Storage) for etcd storage (default with STORAGE_TYPE=lvm)"
	@echo "  deploy-odf       - Deploy OpenShift Data Foundation for distributed storage (multi-node only, requires STORAGE_TYPE=odf)"
	@echo "  SKIP_DEPLOY_STORAGE=true - Use existing StorageClasses; set ETCD_STORAGE_CLASS to your StorageClass name"
	@echo "  upgrade-management - Upgrade management cluster OCP version (optional: MANAGEMENT_UPGRADE_TARGET_VERSION, defaults to z+1)"
	@echo "  upgrade-hosted    - Upgrade hosted cluster via DPFHCPProvisioner (optional: UPGRADE_HOSTED_CLUSTER_NAME, HOSTED_UPGRADE_TARGET_VERSION)"
	@echo "  upgrade-dpu       - Upgrade DPUs by creating a new BFB and patching DPUDeployment (optional: DPU_UPGRADE_BFB_URL)"
	@echo "  upgrade-dpf       - Interactive DPF operator upgrade (user-friendly wrapper for prepare-dpf-manifests)"
	@echo "  prepare-dpu-files - Prepare post-installation manifests with custom values"
	@echo "  prepare-zt-dpu-services - Regenerate Zero Trust DPU service manifests (scale-out/in)"
	@echo "  generate-overrides - Write DPUServiceTemplate overrides ConfigMap (also via GENERATE_DPUSERVICETEMPLATE_OVERRIDES=true)"
	@echo "  deploy-dpu-services - Deploy DPU services to the cluster (host-trusted or zero-trust per DPF_DEPLOYMENT_MODE)"
	@echo "  run-custom-postinstall-script - Run CUSTOM_POSTINSTALL_SCRIPT (file or http(s) URL, with args); also last make all step"
	@echo "  scale-out-zt-dpus - Create DPUNodes for hosts added to WORKER_<N>_DPU_BMC_IPS and refresh per-DPU services"
	@echo "  scale-in-zt-dpus - Remove one host's Zero Trust DPUNode and DPUs (usage: make scale-in-zt-dpus DPU_NODE=dpu-node-worker-<N>)"
	@echo "  enable-kata       - OSC (inert KataConfig) + kata-coldplug on worker-dpu (also last make all step when KATA_ENABLED=true)"
	@echo "  enable-argus      - Install the DOCA Argus DPU service (requires ARGUS_ENABLED=true)"
	@echo "  deploy-kata-test  - Deploy kata-dpu-test Deployment (KATA_TEST_REPLICAS, default 1)"
	@echo "  cleanup-kata-vfs  - Rebind stale vfio-pci VFs to mlx5_core on worker-dpu (FORCE=true to skip running-pod check)"
	@echo "  configure-flannel - Deploy flannel IPAM controller for automatic podCIDR assignment"
	@echo "  poweron-workers  - Power on physical workers via ipmitool (no-op if WORKER_COUNT=0)"
	@echo "  restore-host-trusted-dpus - Turn host RShim and host privilege back on through every WORKER_<N>_DPU_BMC_IPS BMC after Zero Trust (part of all)"
	@echo "  reset-dpu-privilege-controls - Set Enabled granular host privilege controls back to Default on every WORKER_<N>_DPU_BMC_IPS BMC before Zero Trust (part of all-zt and scale-out-zt-dpus)"
	@echo "  add-worker-nodes  - Provision worker nodes via BMO/Redfish (uses WORKER_* env vars)"
	@echo "  worker-status     - Display provisioning status for all configured workers"
	@echo "  worker-secure-boot - Read, set, or monitor worker Secure Boot (SECURE_BOOT_ACTION=show|set|wait|all)"
	@echo "  worker-secure-boot-enable - Enable Secure Boot on all workers (optional SECURE_BOOT_TIMEOUT_MINUTES=15)"
	@echo "  worker-secure-boot-disable - Disable Secure Boot on all workers (optional SECURE_BOOT_TIMEOUT_MINUTES=15)"
	@echo "  delete-worker     - Delete a worker (usage: make delete-worker WORKER_NAME=<name>)"
	@echo "  approve-worker-csrs - Approve pending CSRs (one-time, for manual use)"
	@echo "  deploy-csr-approver - Deploy CSR auto-approver CronJob for host cluster workers"
	@echo "  delete-csr-approver - Remove CSR auto-approver from host cluster"
	@echo "  delete-dpf-hcp-provisioner-operator - Remove DPF HCP Provisioner Operator and related resources"
	@echo ""
	@echo "Remote Access:"
	@echo "  deploy-proxy      - Deploy squid proxy on hypervisor for remote cluster access"
	@echo ""
	@echo "Verification:"
	@echo "  verify-deployment     - Full verification: workers + DPU nodes + DPUDeployment"
	@echo "  verify-zt-deployment  - Zero Trust: listed DPUs + hosted Nodes + DPUDeployment + hosted cluster operators"
	@echo "  verify-zt-host-restriction - Check BlueField host restrictions on each Zero Trust tenant worker"
	@echo "  verify-workers        - Wait for worker nodes to be Ready in host cluster"
	@echo "  verify-dpu-nodes      - Wait for DPU nodes to be Ready in DPUCluster"
	@echo "  verify-dpudeployment  - Wait for DPUDeployment to be Ready"
	@echo ""
	@echo "E2E Tests:"
	@echo "  test-go-e2e            - Run Go e2e tests (E2E_GO_LABEL_FILTER=dpudeployment-lifecycle)"
	@echo "  test-manifest          - Validate the Zero Trust DPUFlavorTemplate against DPUFlavor"
	@echo ""
	@echo "Traffic Flow Tests:"
	@echo "  run-traffic-flow-tests - Run kubernetes-traffic-flow-tests for network validation"
	@echo "  tft-setup              - Setup TFT repository and Python environment only"
	@echo "  tft-cleanup            - Remove TFT repository and virtual environment"
	@echo "  tft-show-config        - Display current TFT configuration"
	@echo "  tft-results            - Show results from the most recent test run"
	@echo ""
	@echo "Stress Testing:"
	@echo "  stress-setup           - Set up OVS monitoring infrastructure (ovs-exporter + Prometheus ServiceMonitors)"
	@echo "  stress                 - Run stress test: iperf traffic + kube-burner-ocp node-density-cni with metrics collection"
	@echo "  stress-verify          - Check Prometheus targets, OVS memory, and iperf traffic status"
	@echo "  stress-cleanup         - Remove all stress test resources (monitoring, iperf, ovs-exporter)"
	@echo ""
	@echo "Hypershift Management:"
	@echo "  deploy-mce             - Deploy MultiCluster Engine and enable the HyperShift component"
	@echo "  deploy-dpfhcp          - Deploy DPU worker config and DPF HCP Provisioner Operator"
	@echo "  deploy-hosted-cluster  - Create DPFHCPProvisioner CR and wait for the hosted cluster"
	@echo "  deploy-hypershift      - All-in-one: HyperShift operator + deploy-dpfhcp + deploy-hosted-cluster"
	@echo "  install-hypershift     - Install Hypershift binary and operator (direct method)"
	@echo "  install-hypershift-mce - Alias for deploy-mce"ß
	@echo ""
	@echo "Configuration options:"
	@echo "Cluster Configuration:"
	@echo "  CLUSTER_NAME      - Set cluster name (default: $(CLUSTER_NAME))"
	@echo "  BASE_DOMAIN      - Set base DNS domain (default: $(BASE_DOMAIN))"
	@echo "  OPENSHIFT_VERSION - Set OpenShift version (default: $(OPENSHIFT_VERSION))"
	@echo "  KUBECONFIG       - Path to kubeconfig file (default: $(KUBECONFIG))"
	@echo ""
	@echo "Feature Configuration:"
	@echo "  DISABLE_NFD       - Skip NFD deployment (default: false; always true for Zero Trust)"
	@echo ""
	@echo "Hypershift Configuration:"
	@echo "  HYPERSHIFT_INSTALL_METHOD - How to install HyperShift operator: 'mce' (default, via MultiCluster Engine) or 'binary' (HyperShift CLI/operator image)"
	@echo "  MCE_OPERATOR_CHANNEL - MCE subscription channel (default: stable-2.17)"
	@echo "  HYPERSHIFT_IMAGE  - Hypershift operator image (default: $(HYPERSHIFT_IMAGE)) [used only with binary method]"
	@echo "  HOSTED_CLUSTER_NAME - Name of the hosted cluster (default: $(HOSTED_CLUSTER_NAME))"
	@echo "  CLUSTERS_NAMESPACE - Namespace for clusters (default: $(CLUSTERS_NAMESPACE))"
	@echo "  OCP_RELEASE_IMAGE - OCP release image for hosted cluster (default: $(OCP_RELEASE_IMAGE))"
	@echo ""
	@echo "Network Configuration:"
	@echo "  POD_CIDR         - Set pod CIDR (default: $(POD_CIDR))"
	@echo "  SERVICE_CIDR     - Set service CIDR (default: $(SERVICE_CIDR))"
	@echo "  API_VIP          - Set API VIP address"
	@echo "  INGRESS_VIP      - Set Ingress VIP address"
	@echo ""
	@echo "VM Configuration:"
	@echo "  VM_COUNT         - Number of VMs to create (default: $(VM_COUNT))"
	@echo "  RAM              - RAM in MB for VMs (default: $(RAM))"
	@echo "  VCPUS            - Number of vCPUs for VMs (default: $(VCPUS))"
	@echo "  DISK_SIZE1       - Primary disk size in GB (default: $(DISK_SIZE1))"
	@echo "  DISK_SIZE2       - Secondary disk size in GB (default: $(DISK_SIZE2))"
	@echo "  LIBVIRT_HOST     - Remote libvirt host for VM hosting (e.g., root@192.168.1.100; default: local)"
	@echo ""
	@echo "VM Worker Configuration (day2 Assisted Installer flow):"
	@echo "  VM_WORKER_COUNT      - Number of worker VMs to create (default: 0)"
	@echo "  VM_WORKER_PREFIX     - VM name prefix for workers (default: VM_PREFIX-worker)"
	@echo "  VM_WORKER_RAM        - RAM in MB for worker VMs (default: same as RAM)"
	@echo "  VM_WORKER_VCPUS      - Number of vCPUs for worker VMs (default: same as VCPUS)"
	@echo "  VM_WORKER_DISK_SIZE1 - Primary disk size in GB for worker VMs (default: same as DISK_SIZE1)"
	@echo "  VM_WORKER_DISK_SIZE2 - Secondary disk size in GB for worker VMs (default: same as DISK_SIZE2)"
	@echo ""
	@echo "DPF Configuration:"
	@echo "  DPF_DEPLOYMENT_MODE - Deployment profile: 'host-trusted' (default) or 'zero-trust'"
	@echo "                        Zero Trust: make generate-env DPF_DEPLOYMENT_MODE=zero-trust"
	@echo "                        Zero Trust uses the HyperShift CLI, staticClusterManager, and Redfish"
	@echo "  DPF_VERSION      - DPF operator version (default: $(DPF_VERSION))"
	@echo "  KATA_ENABLED     - If true, make all runs enable-kata last (default: false)"
	@echo "  ZT_DEPLOY_TENANT_CLUSTER - If true, make all-zt ends by deploying the tenant HostedCluster (default: false; needs HYPERSHIFT_INSTALL_METHOD=mce, the default)"
	@echo "  ARGUS_ENABLED    - If true, deploy DOCA Argus with DPU services (default: false)"
	@echo "  SKIP_DEPLOY_STORAGE - If true, skip LSO/LVM/ODF deployment; ETCD_STORAGE_CLASS must point to existing StorageClass (default: false)"
	@echo "  ETCD_STORAGE_CLASS - StorageClass for hosted cluster etcd (default: $(ETCD_STORAGE_CLASS)); required when SKIP_DEPLOY_STORAGE=true"
	@echo ""
	@echo "DPF Installer Configuration:"
	@echo "  DPF_INSTALLER_ENABLED - If true, deploy DPF through the external dpf-installer instead"
	@echo "                          of this repo's scripts; make all/all-zt hand over after the"
	@echo "                          management cluster exists (default: false)"
	@echo "  DPF_INSTALLER_REPO  - dpf-installer git repository (default: $(DPF_INSTALLER_REPO))"
	@echo "  DPF_INSTALLER_REF   - dpf-installer ref to check out (default: $(DPF_INSTALLER_REF))"
	@echo "  DPF_INSTALLER_PATH  - Existing dpf-installer checkout to use instead of cloning"
	@echo "  DPF_INSTALLER_EXTRA_ENV - File with extra KEY=VALUE lines appended to the generated"
	@echo "                        dpf-installer .env (DPU serials, hosted-cluster tuning, bundle"
	@echo "                        overrides); last wins"
	@echo ""
	@echo "MetalLB Configuration:"
	@echo "  HYPERSHIFT_API_IP     - IP address for Hypershift API server LoadBalancer"
	@echo "                          Zero Trust MNO also uses it for the BFB registry; Zero Trust SNO ignores it"
	@echo "                          If not set: Uses NodePort for Hypershift API (multi-node) or default (single-node)"
	@echo ""
	@echo "Post-installation Configuration:"
	@echo "  BFB_URL          - URL for BFB file (default: http://10.8.2.236/bfb/rhcos_4.19.0-ec.4_installer_2025-04-23_07-48-42.bfb)"
	@echo "  VTEP_CIDR        - CIDR pool for OVN-Kubernetes VTEPs on the high-speed fabric (default: 10.0.120.0/22)"
	@echo ""
	@echo "Wait Configuration:"
	@echo "  MAX_RETRIES      - Maximum number of retries for status checks (default: $(MAX_RETRIES))"
	@echo "  SLEEP_TIME       - Sleep time in seconds between retries (default: $(SLEEP_TIME))"
	@echo ""
	@echo "Worker Node Configuration:"
	@echo "  WORKER_COUNT          - Number of workers to provision (default: 0)"
	@echo "  POWER_OFF_WORKERS     - Power off physical workers during clean-all (default: true)"
	@echo "  WORKER_n_NAME         - Worker hostname (e.g., WORKER_1_NAME=openshift-worker-1)"
	@echo "  WORKER_n_BMC_IP       - BMC/iDRAC IP address for Redfish API"
	@echo "  WORKER_n_BMC_USER     - BMC username"
	@echo "  WORKER_n_BMC_PASSWORD - BMC password"
	@echo "  WORKER_n_BOOT_MAC     - Boot NIC MAC address"
	@echo "  WORKER_n_ROOT_DEVICE  - Target installation disk (e.g., /dev/sda)"
	@echo "  WORKER_n_DPU          - Set to 'false' for regular workers, defualt is true (worker-dpu)"
	@echo "  WORKER_NODE_LABELS    - Comma-separated labels for kubelet --node-labels (e.g., node.openshift.io/dpu-host=true)"
	@echo ""
	@echo "CSR Auto-Approval Configuration:"
	@echo "  AUTO_APPROVE_WORKER_CSR     - Deploy CronJob to auto-approve CSRs for host cluster workers (default: false)"
	@echo "  BMH_ENABLE_INSPECTION       - BMO agent hardware inspection on new BMHs (default: false, saves CI time)"
	@echo ""
	@echo "Verification Configuration:"
	@echo "  VERIFY_DEPLOYMENT    - Run verification after 'make all' completes (default: false)"
	@echo "  VERIFY_MAX_RETRIES   - Max retry attempts for verification (default: 60)"
	@echo "  VERIFY_SLEEP_SECONDS - Seconds between verification retries (default: 30)"
	@echo "  CUSTOM_POSTINSTALL_SCRIPT - Script to run at end of make all; file path or http(s) URL, may include args (default: empty)"
	@echo ""
	@echo "Traffic Flow Tests Configuration:"
	@echo "  TFT_REPO_URL         - TFT git repository URL"
	@echo "  TFT_REPO_REV         - Git revision/branch/tag to checkout (default: main)"
	@echo "  TFT_TEST_CASES       - Test cases to run (default: 1-25)"
	@echo "  TFT_DURATION         - Duration per test in seconds (default: 10)"
	@echo "  TFT_CONNECTION_TYPE  - Test type: iperf-tcp, iperf-udp, etc. (default: iperf-tcp)"
	@echo "  TFT_KUBECONFIG       - Path to cluster kubeconfig"
	@echo "  TFT_SERVER_NODE      - K8s node name for server (default: from HBN_HOSTNAME_NODE1)"
	@echo "  TFT_CLIENT_NODE      - K8s node name for client (default: from HBN_HOSTNAME_NODE2)"
	@echo ""
	@echo "Stress Testing Configuration:"
	@echo "  OPENSEARCH_URL           - OpenSearch URL with credentials for kube-burner indexing (required for stress)"
	@echo "  STRESS_DURATION          - Test duration (default: 24h)"
	@echo "  STRESS_PODS_PER_NODE     - Pods per node for node-density-cni (default: 64)"
	@echo "  STRESS_CHURN_PERCENT     - Percentage of pods churned per cycle (default: 50)"
	@echo "  STRESS_CHURN_DELAY       - Delay between churn cycles (default: 2m)"
