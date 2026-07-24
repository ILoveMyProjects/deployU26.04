# QuickDeploy for Ubuntu Server 26.04 LTS

QuickDeploy is an interactive application-stack installer for a fresh Ubuntu Server 26.04 LTS system. It first collects every selection and required value, displays a complete summary, and starts installation only after confirmation.

Version 0.3.1 changes questionnaire validation so an invalid value no longer terminates the installer. The installer explains exactly what is wrong and asks for the same value again, while preserving the Back option. Final service checks are non-fatal and report individual warnings without deleting the completed installation. Version 0.3 added Back navigation and reverse-proxy mode. Version 0.2 added automatic Git project-directory naming, web-root detection, and saved-configuration loading.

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



## Questionnaire navigation

Every questionnaire input, menu, checklist, and decision screen includes a **Back** option. Back returns to the previous logical section instead of terminating the installer. The final summary also allows returning to the last section before installation starts.

## Invalid values and final checks

Invalid questionnaire values do not terminate the installer. QuickDeploy displays the rejected value and the required format, then opens the same field again. This applies to project names, repository URLs, branches, domains, IP addresses, ports, Linux users, database identifiers, SSH keys, queue settings, cron values, and backup settings.

The final health-check stage checks only components selected for installation. A failed check is reported by service name, written to `/var/log/quickdeploy.log`, and shown as a warning. The generated configuration, cloned application, credentials report, and saved answers are retained.

Git SSH authentication and repository cloning are also recoverable. If either step fails, QuickDeploy displays the provider or Git error and offers to retry, re-enter the repository URL and branch, continue without cloning, or stop deliberately. A successful Bitbucket message containing `authenticated via ssh key` is treated as successful even though Bitbucket disables shell access.

The questionnaire sections are: components, project, network/domain, web server, database, PHP, Node.js, Git, runtime processes, HTTPS, security, and cron/backups.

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

After selecting a saved configuration, the installer displays its summary and lets you install it, start a new questionnaire, or return to the saved-profile list. Saved configuration files are root-owned and use permission mode `600`.

## Available components

You can configure:

- an application type: Laravel, standard PHP, Node.js, a static website/SPA, or services only;
- a web server: Nginx, Apache, or Caddy;
- a database: MariaDB, MySQL, or PostgreSQL;
- PHP-FPM using versions detected in the active APT repositories;
- Node.js using a dynamically retrieved list of supported release lines, including the recommended LTS and latest Current release;
- pnpm, Composer, Redis, and Laravel Reverb;
- UFW, Fail2ban, SSH hardening, cron, Laravel queues, and systemd or Supervisor;
- local HTTPS through Certbot or automatic TLS with Caddy in direct mode;
- file and database backups with retention settings;
- Git cloning and either manual deployment or scheduled polling for new commits.

## Network, domain, and reverse-proxy modes

QuickDeploy first asks how the server is reached:

1. **Direct Internet mode** — the domain points to this server. QuickDeploy asks for the public IPv4 address and local bind address. If local HTTPS is selected, it verifies DNS A/AAAA records before requesting a certificate.
2. **Reverse-proxy / Nginx Proxy Manager mode** — the application server is a backend on the LAN. QuickDeploy does not require a public IP, disables local certificate installation, and asks for:
   - the backend LAN bind address;
   - the Nginx Proxy Manager or reverse-proxy IPv4 address;
   - the public domain and optional aliases;
   - whether the public-facing protocol at the proxy is HTTPS or HTTP.

In reverse-proxy mode, the generated web server listens on HTTP port 80 at the selected backend address. HTTPS terminates at Nginx Proxy Manager. The final report prints the backend target in this form:

```text
http://<backend-lan-ip>:80
```

When UFW is enabled and a reverse-proxy IP was supplied, QuickDeploy allows backend HTTP only from that proxy address. Port 443 is not opened on the application server.

For Nginx Proxy Manager, create a Proxy Host with:

```text
Domain Names:    the domain entered in QuickDeploy
Scheme:          http
Forward Host/IP: the backend LAN IP from the QuickDeploy report
Forward Port:    80
Websockets:      enabled for Node.js or Laravel Reverb
SSL:             configured only in Nginx Proxy Manager
```

Nginx, Apache, and Caddy backend configurations preserve trusted forwarded information when a reverse-proxy IP is provided. Nginx is the recommended backend choice behind Nginx Proxy Manager.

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

- One run configures one project. Run the installer again and choose a saved configuration or start a new one for another application. The questionnaire supports Back navigation before installation starts.
- A Laravel project must already exist in a Git repository. The installer does not create a new Laravel application from scratch.
- Automatic deployment uses scheduled Git polling, not webhooks.
- WordPress and Docker are not installed.
- The installer does not automatically replace an existing MySQL installation with MariaDB, or MariaDB with MySQL.
- A complete installation of every possible component combination has not been executed on a production Ubuntu 26.04 server.

## Production precautions

Run the installer first on a fresh VPS or after creating a server snapshot. Ensure the server has outbound access to Ubuntu repositories, nodejs.org, Composer, and the selected Git provider.

For direct-mode HTTPS, DNS records must already point to the server, and inbound ports 80 and 443 must not be blocked. In reverse-proxy mode, configure the public certificate and domain routing on Nginx Proxy Manager; the application server only needs backend HTTP reachability from the proxy.

Review the final summary carefully before confirming installation. Store the generated credentials report securely and remove obsolete copies after transferring the required credentials to a password manager.

## Validation performed

The English script preserves the installation logic of the Polish version. The following checks were performed on the generated file:

- Bash syntax validation with `bash -n`;
- verification that the installer UI, reports, generated placeholder pages, deployment messages, and SSH finalization messages are in English;
- project identifier normalization tests, including domain-style input;
- Git repository-name to application-directory tests;
- automatic web-root tests for project root, `dist/`, and `public/`;
- saved configuration write/read and selected-component restoration tests;
- Back-navigation state-machine tests, including returning from the project section to components;
- reverse-proxy questionnaire tests confirming no public IP requirement and automatic local-SSL removal;
- verification that the ZIP contains only `README.md` and `start.sh`.

The installer performs privileged and potentially destructive system changes. Use it on a fresh server or after taking a recoverable snapshot.
