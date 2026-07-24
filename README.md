# QuickDeploy for Ubuntu Server 26.04 LTS

QuickDeploy is an interactive application-stack installer for a fresh Ubuntu Server 26.04 LTS system. It first collects every selection and required value, displays a complete summary, and starts installation only after confirmation.

Version 0.2 adds automatic Git project-directory naming, project identifier normalization, automatic web-root detection, and saved-configuration loading on later runs.

## Running the installer

From an existing local copy of the repository:

```bash
chmod +x start.sh
sudo ./start.sh
```

The script intentionally refuses to run on Ubuntu versions other than 26.04.

## Downloading from GitHub and running automatically

The recommended first-run method clones the repository, validates the Bash syntax, and only then starts the installer:

```bash
sudo apt update
sudo apt install -y git

sudo rm -rf /opt/deployU26.04
sudo git clone --depth 1 \
  https://github.com/ILoveMyProjects/deployU26.04.git \
  /opt/deployU26.04

cd /opt/deployU26.04
sudo bash -n start.sh
sudo chmod 700 start.sh
sudo ./start.sh
```

For a fully automatic download-and-run operation, use:

```bash
sudo bash -c '
set -Eeuo pipefail

apt-get update
apt-get install -y git

rm -rf /opt/deployU26.04
git clone --depth 1 \
  https://github.com/ILoveMyProjects/deployU26.04.git \
  /opt/deployU26.04

cd /opt/deployU26.04
bash -n start.sh
chmod 700 start.sh
exec ./start.sh
'
```

Do not pipe the remote script directly into Bash with `curl | bash`. Saving the repository locally allows the script syntax and contents to be checked before privileged execution.

## Updating an existing installation copy

To download the latest commit from the repository and start the installer again:

```bash
cd /opt/deployU26.04
sudo git fetch --prune origin
sudo git reset --hard origin/HEAD
sudo bash -n start.sh
sudo chmod 700 start.sh
sudo ./start.sh
```

`git reset --hard` removes uncommitted changes inside `/opt/deployU26.04`. Do not use it if that directory contains local modifications that must be preserved.


## Project identifier and Git directory handling

The project identifier accepts a normal identifier or a domain name. Characters that are unsafe in service names and configuration filenames are normalized automatically:

```text
soptykzlotno.pl -> soptykzlotno-pl
My_Project -> my-project
```

When Git is selected, the installer asks for the repository URL before the project details and derives the application directory from the repository name. It does **not** ask for a separate application folder.

For example:

```text
Repository: git@github.com:owner/site-folder.git
Directory:  /var/www/site-folder
```

Without Git, the application directory can still be entered manually.

## Automatic web-root detection

After cloning the repository and running any selected frontend build, QuickDeploy detects the directory that should be exposed by Nginx, Apache, or Caddy.

The detection checks, in order where appropriate:

```text
public/
dist/
build/
out/
web/
public_html/
project root
```

Laravel uses `public/`. A compiled frontend can use `dist/`, `build/`, or `out/`. A plain HTML/JavaScript project containing `index.html` in the repository root is served directly from the project root.

The detected path is included in the log and final credentials report. Hidden files such as `.git` and `.env` are blocked by the generated web-server configuration.

## Loading a saved configuration

QuickDeploy stores the completed questionnaire in:

```text
/root/quickdeploy/<project-id>/answers.env
```

When the installer is started again and saved configurations exist, it asks whether to:

- load a saved configuration; or
- start a new configuration from the beginning.

After selecting a saved configuration, the installer displays its summary and asks for confirmation before installation. Choosing **No** returns to a fresh questionnaire. Saved configuration files are root-owned and use permission mode `600`.

## Available components

You can configure:

- an application type: Laravel, standard PHP, Node.js, a static website/SPA, or services only;
- a web server: Nginx, Apache, or Caddy;
- a database: MariaDB, MySQL, or PostgreSQL;
- PHP-FPM using versions detected in the active APT repositories;
- Node.js using a dynamically retrieved list of supported release lines, including the recommended LTS and latest Current release;
- pnpm, Composer, Redis, and Laravel Reverb;
- UFW, Fail2ban, SSH hardening, cron, Laravel queues, and systemd or Supervisor;
- HTTPS through Certbot or automatic TLS with Caddy;
- file and database backups with retention settings;
- Git cloning and either manual deployment or scheduled polling for new commits.

## Domain and IP address handling

The installer asks separately for:

- the public IPv4 address used by the domain DNS record, either detected automatically or entered manually;
- the local bind address, using all interfaces, a detected interface address, or a manually entered address;
- the primary domain, optional aliases, and a separate domain for Laravel Reverb.

Before requesting a certificate, the installer verifies DNS A and AAAA records. The A record must include the selected public IPv4 address. Every AAAA record must match a global IPv6 address assigned locally to the server.

This distinction is important on servers behind NAT, where the public IP address may not be assigned directly to a local interface.

## SSH deployment key for Bitbucket, GitHub, or GitLab

When the deployment-key option is selected, the installer:

1. creates a dedicated ED25519 key for the deployment user;
2. displays the public key and the location where it should be added;
3. stores or retrieves the Git server host key;
4. tests SSH authentication;
5. clones the repository only after the key setup stage.

For automatic cron deployment, the generated key has no passphrase. Grant it only the permissions required by the repository, preferably read-only access. The private key is never copied into the final credentials report.

The deployment key is separate from the administrator key used to sign in to the server.

## Generated files

For a normalized project identifier such as `my-app`, the main generated files are:

```text
/root/quickdeploy/my-app/credentials.txt
/root/quickdeploy/my-app/answers.env
/var/log/quickdeploy.log
/usr/local/sbin/quickdeploy-deploy-my-app
/usr/local/sbin/quickdeploy-backup-my-app
```

The credentials report and saved answers use permissions `600`, while their directory uses `700`. The report contains generated usernames, passwords, ports, application path, detected web root, Reverb credentials, and the public deployment key.

The report is not encrypted. It is protected by filesystem permissions and is intended to be readable only by root.

## Safe SSH port migration

When the SSH port is changed, the installer temporarily keeps both the old and new ports active.

Open a second SSH session and verify that authentication works on the new port. Only then run the finalization command listed in the credentials report. That command removes the old QuickDeploy SSH, UFW, and Fail2ban port rules.

Do not close the original SSH session until the new connection has been tested successfully.

## Git deployment modes

QuickDeploy can create a deployment command such as:

```text
sudo /usr/local/sbin/quickdeploy-deploy-my-app
```

Deployment can be triggered manually or by a cron job that periodically checks whether the remote branch contains a different commit. The cron mode uses polling rather than a webhook.

For Laravel projects, deployment can optionally run database migrations, install dependencies, build frontend assets, optimize the application, and restart queues or Reverb.

## Backups

The installer can configure daily or weekly backups with a selected execution time and retention period. Database credentials are not embedded directly in the backup script where avoidable, and application backups exclude common generated directories such as `vendor`, `node_modules`, and logs.

Backup files are stored under:

```text
/var/backups/quickdeploy/<project-id>
```

## Limitations

- One run configures one project. Run the installer again and choose a saved configuration or start a new one for another application.
- A Laravel project must already exist in a Git repository. The installer does not create a new Laravel application from scratch.
- Automatic deployment uses scheduled Git polling, not webhooks.
- WordPress and Docker are not installed.
- The installer does not automatically replace an existing MySQL installation with MariaDB, or MariaDB with MySQL.
- A complete installation of every possible component combination has not been executed on a production Ubuntu 26.04 server.

## Production precautions

Run the installer first on a fresh VPS or after creating a server snapshot. Ensure the server has outbound access to Ubuntu repositories, nodejs.org, Composer, and the selected Git provider.

For HTTPS, DNS records must already point to the server, and inbound ports 80 and 443 must not be blocked by the hosting provider firewall, cloud security rules, NAT configuration, or upstream network controls.

Review the final summary carefully before confirming installation. Store the generated credentials report securely and remove obsolete copies after transferring the required credentials to a password manager.

## Validation performed

The English script preserves the installation logic of the Polish version. The following checks were performed on the generated file:

- Bash syntax validation with `bash -n`;
- verification that the installer UI, reports, generated placeholder pages, deployment messages, and SSH finalization messages are in English;
- project identifier normalization tests, including domain-style input;
- Git repository-name to application-directory tests;
- automatic web-root tests for project root, `dist/`, and `public/`;
- saved configuration write/read and selected-component restoration tests;
- verification that the ZIP contains only `README.md` and `start.sh`.

The installer performs privileged and potentially destructive system changes. Use it on a fresh server or after taking a recoverable snapshot.
