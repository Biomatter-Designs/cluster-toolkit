# GCP accounts and buckets

Project `bmd-gcp-prod-main`, set up by hand in the console. No account has
a key except Vault's own; everyone else gets 1-hour tokens from Vault.

| Account | Used by | Can |
|---|---|---|
| `hpc-slurm-controller-node` | the on-prem controller (`resume.py`, `suspend.py`) | start and delete VMs (Compute Instance Admin), run them as the node account only, read the config bucket |
| `hpc-slurm-compute-node` | the cloud nodes themselves | read the config bucket, its region's data bucket and the inputs bucket, write the results bucket; labels and tags (custom role `tagger`) |
| `hpc-deployer` | deploys from the operator | instance templates, write the config bucket, Terraform state |
| `hpc-packer` | image builds from the operator | build VMs and images |
| `hpc-results-pull` | the results pull on the on-prem login node (bmd-ansible `hpc_results_pull`) | read the results bucket |
| `hpc-inputs-stage` | job input uploads from the on-prem controller (bmd-ansible `hpc_inputs_stage`, burst buffer) | write and delete in the inputs bucket |
| `hpc-data-sync` | the data sync from the operator (bmd-ansible `hpc_data_sync`) | copy the newest data version to the other regions' buckets, delete old versions in all of them |
| `vault-gcp` | Vault | only create tokens for the accounts above that use them |

| Bucket | Holds | Written by |
|---|---|---|
| `bmd-hpc-slurm-config` | the cluster config the nodes read at boot | the deployer |
| `bmd-hpc-tfstate` | Terraform state (versioned) | the deployer |
| `bmd-hpc-results` | job output from `/scratch/<jobid>`; the login node pulls it on-prem, the bucket deletes it after 30 days ([running-jobs.md](running-jobs.md)); one for all regions | the cloud nodes |
| `bmd-hpc-inputs` | job inputs, one archive per input folder version, plus `_jobs/<jobid>.json`; unused archives removed after 7 days by the controller, 60-day lifecycle as a backstop ([running-jobs.md](running-jobs.md)); one for all regions | the controller (`hpc-inputs-stage`) |
| `bmd-hpc-data-<region>` | read-only data for jobs ([running-jobs.md](running-jobs.md)), one per region; europe-west4 is the main one | main: by hand for now; others: `hpc-data-sync` |

## Why it's set up like this

- **No keys:** a leaked token stops working within the hour.
- **"Act as" only on the node account:** the controller can start VMs as
  `hpc-slurm-compute-node` and as no other account.
- **Token rights per account, not per project:** Vault can only mint tokens
  for the accounts listed.
- **The controller can't change the network or the setup:** that's the
  deployer's job.

The controller's and the nodes' rights were checked where they run, with
known extras and how to check: bmd-ansible `docs/infrastructure.md`,
"Checked rights". Exact grants: same file, "Google Cloud access".
