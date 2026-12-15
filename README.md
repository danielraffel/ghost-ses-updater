# Ghost SES Updater

This repository adds Amazon SES email delivery and email analytics to a self-hosted Ghost installation. Once configured, it supports both transactional messages such as invitations and password resets and newsletter emails. The patched Admin UI shows the active provider and whether the configuration comes from `config.production.json` or another source.

![Ghost Admin showing Amazon SES and configuration source](docs/admin-ses-status.png) It includes a guarded Google Cloud workflow that creates a replacement VM, updates Ghost, applies the SES overlay, verifies the result, and transfers the existing static IP only after the candidate is healthy.

The implementation was tested against Ghost 6.84.0 on Google Cloud. The SES account and event configuration were established some time ago and have not been freshly re-created for this release. Treat the setup steps as a tested configuration path and verify your own AWS account, region, sending limits, and DNS before relying on it.

## What you provide

There are two stages. The first stage configures Amazon SES for your domain. The second stage updates Ghost and reapplies the SES integration whenever Ghost releases a new version.

For the first stage, provide:

- An AWS account and region
- A verified sender address or domain in SES
- Production SES access if the account is still in the sandbox
- An IAM credential with the SES, SNS, and SQS permissions used by the setup
- A domain provider where you can add verification and email-authentication DNS records
- An SQS queue URL and configuration values in `.env`

For the recurring update, provide:

- A Ghost installation on a supported GCP VM
- `gcloud` access to the project
- SSH access to the VM
- A matching Ghost source checkout when deploying the Admin build

The recurring updater does two things together. It updates the Ghost installation to the latest release, then reapplies and verifies the SES server and Admin patches for that release.

## First-time SES setup

Install the AWS CLI before running the SES setup script. Confirm it is available and authenticated for the region you plan to use.

```bash
aws --version
aws sts get-caller-identity
```

Install it from the [AWS CLI installation guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html) if either command is unavailable. Configure credentials with `aws configure` or an AWS profile. Do not put credentials in shell history or commit them to `.env`.

1. Verify the sender identity in Amazon SES.
2. Request production access if the account is still in the SES sandbox.
3. Run `./setup-aws-infrastructure.sh` with the variables in `.env`.
4. Confirm the configuration set publishes delivery, open, click, bounce, and complaint events to SNS/SQS. Ghost analytics uses SQS. Keep click tracking disabled in SES if Ghost is handling newsletter links.
5. Restrict IAM credentials to the SES, SNS, and SQS actions required by setup and runtime.

Never commit `.env`, AWS keys, server addresses, or SSH keys.

## Where things live

- Local private settings live in `.env`, which is ignored by Git.
- Run updates from the root of this repository with `./update.sh`.
- Ghost runtime settings live on the server in `/var/www/ghost/config.production.json`.
- The patcher creates rollback files under `/tmp` and backs up the existing admin directory before replacing it.

## Local rehearsal

Before touching a live server, apply the release-specific patch to a local Ghost checkout or disposable Ghost installation. Build the matching admin UI, run the focused SES tests, start Ghost locally, and run `verify-ses-installation.sh` against that installation. This lets you catch patch and layout changes before the GCP updater performs a live cutover.

The local rehearsal is a validation step. It does not replace the machine-image backup and candidate-VM checks in the GCP workflow.

## Google Cloud update

Install `gcloud`, `jq`, `curl`, `expect`, and `ssh`. Copy `.env.example` to `.env` and configure the project, zone, VM, SSH access, SES values, and matching Ghost source checkout.

Run a read-only check first:

```bash
./update.sh precheck
```

Run the guarded replacement-VM update:

```bash
./update.sh ses speedy adminui
```

The updater checks that the SES patch bundle matches the latest Ghost release, creates a machine-image backup, installs Ghost on a candidate VM, applies and verifies the SES overlay, optionally deploys the matching admin build, checks HTTP health, returns the candidate to its normal machine size, and asks before transferring the existing IP.

Port the patch bundle to a new Ghost release and build its admin UI before running the command. The release alignment gate intentionally stops when versions differ.

## Traditional hosting

For a host that cannot create replacement VMs, take a provider snapshot or backup, then run:

```bash
./apply-ses-patch.sh --update-config /var/www/ghost
./verify-ses-installation.sh /var/www/ghost
```

Restart Ghost only after verification passes. Keep a provider snapshot and a copy of the previous Ghost version so rollback does not depend on this script. Set `GHOST_DIR` when using `patch-ses-only.sh` with a nonstandard installation path.

This path has not been tested on a traditional hosting provider. It should work when the host has a normal Ghost installation, SSH access, and a provider snapshot or backup. Adapt the installation path and service commands for your host. The patcher may leave a backup directory under `/tmp` and a previous admin backup beside the active admin files. Remove those only after you have verified the update and no rollback is needed.

## Customization

The patch files target a specific Ghost release. Port them when Ghost changes the affected server or admin files. Adapt VM discovery, backup, candidate creation, health checks, and IP cutover for another provider while preserving the release gate and post-patch verification.

## Status

This project was extracted from a private, production-tested deployment so others can inspect and adapt the SES integration. The 6.84.0 production update was run from this public repository on Google Cloud. Treat the release-specific patch bundle as a starting point and port it when Ghost changes the affected files.
